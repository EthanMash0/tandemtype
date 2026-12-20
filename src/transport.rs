//! A single TLS connection per session. The invitation carries a pin for
//! the ephemeral server certificate and a separate random client credential.
use crate::protocol::{MAX_BYTES, VERSION, check_label};
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use openssl::{
    asn1::{Asn1Integer, Asn1Time},
    bn::BigNum,
    ec::{EcGroup, EcKey},
    hash::MessageDigest,
    nid::Nid,
    pkey::PKey,
    rand::rand_bytes,
    sha::sha256,
    x509::{X509, X509NameBuilder},
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{net::SocketAddr, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};
use tokio_native_tls::{
    TlsAcceptor, TlsConnector, TlsStream,
    native_tls::{self, Identity, Protocol},
};

const HANDSHAKE: Duration = Duration::from_secs(15);
const DOMAIN: &str = "collab.invalid";
pub trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Stream for T {}
type Socket = Box<dyn Stream>;
pub type Connection = TlsStream<Socket>;

pub async fn send<T: Serialize>(tx: &mut (impl AsyncWrite + Unpin), msg: &T) -> Result<()> {
    let bytes = serde_json::to_vec(msg)?;
    tx.write_u32(bytes.len().try_into()?).await?;
    tx.write_all(&bytes).await?;
    tx.flush().await?;
    Ok(())
}

pub async fn receive<T: DeserializeOwned>(rx: &mut (impl AsyncRead + Unpin)) -> Result<T> {
    let len = rx.read_u32().await? as usize;
    ensure!(len <= MAX_BYTES * 6 + 4096, "oversized peer frame");
    let mut bytes = vec![0; len];
    rx.read_exact(&mut bytes).await?;
    Ok(serde_json::from_slice(&bytes)?)
}

#[derive(Deserialize, Serialize)]
struct Hello {
    version: u8,
    name: String,
}

async fn greet(stream: &mut Connection, name: String) -> Result<String> {
    send(
        stream,
        &Hello {
            version: VERSION,
            name,
        },
    )
    .await?;
    let peer: Hello = receive(stream).await?;
    ensure!(peer.version == VERSION, "incompatible protocol");
    check_label(&peer.name)?;
    Ok(peer.name)
}

fn identity() -> Result<(Identity, [u8; 32])> {
    let group = EcGroup::from_curve_name(Nid::X9_62_PRIME256V1)?;
    let key = PKey::from_ec_key(EcKey::generate(&group)?)?;
    let mut name = X509NameBuilder::new()?;
    name.append_entry_by_text("CN", DOMAIN)?;
    let name = name.build();
    let mut cert = X509::builder()?;
    cert.set_version(2)?;
    cert.set_subject_name(&name)?;
    cert.set_issuer_name(&name)?;
    let serial = BigNum::from_u32(1)?;
    cert.set_serial_number(Asn1Integer::from_bn(&serial)?.as_ref())?;
    cert.set_not_before(Asn1Time::days_from_now(0)?.as_ref())?;
    cert.set_not_after(Asn1Time::days_from_now(1)?.as_ref())?;
    cert.set_pubkey(&key)?;
    cert.sign(&key, MessageDigest::sha256())?;
    let cert = cert.build();
    Ok((
        Identity::from_pkcs8(&cert.to_pem()?, &key.private_key_to_pem_pkcs8()?)?,
        sha256(&cert.to_der()?),
    ))
}

struct Credentials {
    acceptor: TlsAcceptor,
    pin: [u8; 32],
    secret: [u8; 32],
}
impl Credentials {
    fn new() -> Result<Self> {
        let (id, pin) = identity()?;
        let mut secret = [0; 32];
        rand_bytes(&mut secret)?;
        let mut builder = native_tls::TlsAcceptor::builder(id);
        builder.min_protocol_version(Some(Protocol::Tlsv12));
        Ok(Self {
            acceptor: builder.build()?.into(),
            pin,
            secret,
        })
    }

    async fn accept(&self, raw: Socket, name: String) -> Result<(Connection, String)> {
        let mut tls = self.acceptor.accept(raw).await?;
        let mut token = [0; 32];
        tls.read_exact(&mut token).await?;
        ensure!(
            openssl::memcmp::eq(&token, &self.secret),
            "invitation rejected"
        );
        let peer = greet(&mut tls, name).await?;
        Ok((tls, peer))
    }
}

async fn authenticate(
    raw: Socket,
    pin: &[u8],
    secret: &[u8],
    name: String,
) -> Result<(Connection, String)> {
    // Self-signed, single-session identities. Replace Web PKI with an exact
    // DER pin check before writing *any* application bytes (including secret).
    let connector = TlsConnector::from(
        native_tls::TlsConnector::builder()
            .min_protocol_version(Some(Protocol::Tlsv12))
            .danger_accept_invalid_certs(true)
            .danger_accept_invalid_hostnames(true)
            .build()?,
    );
    let mut tls = connector.connect(DOMAIN, raw).await?;
    let cert = tls
        .get_ref()
        .peer_certificate()?
        .context("missing host certificate")?;
    ensure!(
        sha256(&cert.to_der()?) == pin,
        "host certificate does not match invitation"
    );
    tls.write_all(secret).await?;
    let peer = greet(&mut tls, name).await?;
    Ok((tls, peer))
}

pub struct Host {
    credentials: Credentials,
    listener: Option<TcpListener>,
    pub invite: String,
}

impl Host {
    pub async fn bind(address: SocketAddr) -> Result<Self> {
        let credentials = Credentials::new()?;
        let listener = if pipes_enabled() {
            None
        } else {
            Some(TcpListener::bind(address).await?)
        };
        let addr = match &listener {
            Some(l) => l.local_addr()?,
            None => address,
        };
        let token = B64.encode([credentials.pin, credentials.secret].concat());
        Ok(Self {
            credentials,
            listener,
            invite: format!("{addr}/{token}"),
        })
    }

    pub async fn accept(self, name: String) -> Result<(Connection, String)> {
        loop {
            let raw: Socket = if let Some(listener) = &self.listener {
                let (tcp, _) = listener.accept().await?;
                tcp.set_nodelay(true)?;
                Box::new(tcp)
            } else {
                pipe(true)?
            };
            if let Ok(Ok(session)) =
                timeout(HANDSHAKE, self.credentials.accept(raw, name.clone())).await
            {
                return Ok(session);
            }
        }
    }
}

pub async fn join(invite: &str, name: String) -> Result<(Connection, String)> {
    let (address, token) = invite
        .trim()
        .split_once('/')
        .context("expected address:port/token")?;
    let addr: SocketAddr = address.parse()?;
    let bytes = B64.decode(token)?;
    ensure!(bytes.len() == 64, "invalid invitation");
    timeout(HANDSHAKE, async {
        let raw: Socket = if pipes_enabled() {
            pipe(false)?
        } else {
            let tcp = TcpStream::connect(addr).await?;
            tcp.set_nodelay(true)?;
            Box::new(tcp)
        };
        authenticate(raw, &bytes[..32], &bytes[32..], name).await
    })
    .await
    .context("connection timed out")?
}

fn pipes_enabled() -> bool {
    cfg!(all(target_os = "linux", feature = "test-pipes"))
        && std::env::var_os("COLLAB_TEST_PIPE_DIR").is_some()
}
#[cfg(all(target_os = "linux", feature = "test-pipes"))]
fn pipe(host: bool) -> Result<Socket> {
    use tokio::net::unix::pipe::OpenOptions;
    let dir = std::path::PathBuf::from(std::env::var_os("COLLAB_TEST_PIPE_DIR").unwrap());
    let (rx, tx) = if host { ("in", "out") } else { ("out", "in") };
    let mut options = OpenOptions::new();
    options.read_write(true);
    Ok(Box::new(tokio::io::join(
        options.open_receiver(dir.join(rx))?,
        options.open_sender(dir.join(tx))?,
    )))
}
#[cfg(not(all(target_os = "linux", feature = "test-pipes")))]
fn pipe(_: bool) -> Result<Socket> {
    unreachable!()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn verify_both_identities() {
        let host = Credentials::new().unwrap();
        for (pin, secret, success) in [
            (host.pin, host.secret, true),
            ([0; 32], host.secret, false),
            (host.pin, [0; 32], false),
        ] {
            let (a, b) = tokio::io::duplex(32 * 1024);
            let (server, client) = tokio::join!(
                host.accept(Box::new(a), "alice".into()),
                authenticate(Box::new(b), &pin, &secret, "bob".into())
            );
            if success {
                assert_eq!(server.unwrap().1, "bob");
                assert_eq!(client.unwrap().1, "alice");
            } else {
                assert!(server.is_err() && client.is_err());
            }
        }
    }
}
