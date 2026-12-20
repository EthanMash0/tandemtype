//! One TLS connection per guest. The invitation carries a random secret.
//! Both endpoints authenticate the TLS server certificate with that secret.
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
    sign::Signer,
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
const DOMAIN: &str = "tandemtype.invalid";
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
pub struct Peer {
    version: u8,
    pub name: String,
    // Older v3 peers ignore extra hello fields but strictly validate
    // cursor frames. Only send the new field when both peers support it.
    #[serde(default)]
    pub insert_cursor: bool,
}

async fn greet(stream: &mut Connection, name: String) -> Result<Peer> {
    send(
        stream,
        &Peer {
            version: VERSION,
            name,
            insert_cursor: true,
        },
    )
    .await?;
    let peer: Peer = receive(stream).await?;
    ensure!(peer.version == VERSION, "incompatible protocol");
    check_label(&peer.name)?;
    Ok(peer)
}

fn identity() -> Result<Identity> {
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
    Ok(Identity::from_pkcs8(
        &cert.to_pem()?,
        &key.private_key_to_pem_pkcs8()?,
    )?)
}

type Secret = [u8; 16];

fn proof(secret: &Secret, role: &[u8], endpoint: &[u8], challenge: &[u8; 32]) -> Result<Vec<u8>> {
    let key = PKey::hmac(secret)?;
    let mut mac = Signer::new(MessageDigest::sha256(), &key)?;
    // Fixed protocol v2 prefix. Changing it would invalidate existing peer handshakes.
    mac.update(b"collab/v2/")?;
    mac.update(role)?;
    mac.update(endpoint)?;
    mac.update(challenge)?;
    Ok(mac.sign_to_vec()?)
}

// Bind both proofs to the certificate on this TLS connection (RFC 5929).
// Never send the invitation secret or expose names or edits before verification.
async fn verify(tls: &mut Connection, secret: &Secret, host: bool) -> Result<()> {
    let endpoint = tls
        .get_ref()
        .tls_server_end_point()?
        .context("missing TLS channel binding")?;
    ensure!(
        endpoint.len() == 32,
        "expected a SHA-256 certificate digest"
    );
    let mut challenge = [0; 32];
    if host {
        rand_bytes(&mut challenge)?;
        tls.write_all(&challenge).await?;
        tls.write_all(&proof(secret, b"host", &endpoint, &challenge)?)
            .await?;
    } else {
        tls.read_exact(&mut challenge).await?;
    }
    let mut received = [0; 32];
    tls.read_exact(&mut received).await?;
    let role: &[u8] = if host { b"guest" } else { b"host" };
    let expected = proof(secret, role, &endpoint, &challenge)?;
    ensure!(
        openssl::memcmp::eq(&received, &expected),
        "invitation does not match this session"
    );
    if !host {
        tls.write_all(&proof(secret, b"guest", &endpoint, &challenge)?)
            .await?;
    }
    Ok(())
}

struct Credentials {
    acceptor: TlsAcceptor,
    secret: Secret,
}
impl Credentials {
    fn new() -> Result<Self> {
        let id = identity()?;
        let mut secret = Secret::default();
        rand_bytes(&mut secret)?;
        let mut builder = native_tls::TlsAcceptor::builder(id);
        builder.min_protocol_version(Some(Protocol::Tlsv12));
        Ok(Self {
            acceptor: builder.build()?.into(),
            secret,
        })
    }

    async fn accept(&self, raw: Socket, name: String) -> Result<(Connection, Peer)> {
        let mut tls = self.acceptor.accept(raw).await?;
        verify(&mut tls, &self.secret, true).await?;
        let peer = greet(&mut tls, name).await?;
        Ok((tls, peer))
    }
}

async fn authenticate(raw: Socket, secret: &Secret, name: String) -> Result<(Connection, Peer)> {
    // The ephemeral certificate is authenticated by verify() instead of Web PKI.
    let connector = TlsConnector::from(
        native_tls::TlsConnector::builder()
            .min_protocol_version(Some(Protocol::Tlsv12))
            .danger_accept_invalid_certs(true)
            .danger_accept_invalid_hostnames(true)
            .build()?,
    );
    let mut tls = connector.connect(DOMAIN, raw).await?;
    verify(&mut tls, secret, false).await?;
    let peer = greet(&mut tls, name).await?;
    Ok((tls, peer))
}

pub struct Host {
    credentials: Credentials,
    listener: Option<TcpListener>,
    address: SocketAddr,
    pub invite: String,
    #[cfg(unix)]
    local: Option<crate::local_code::LocalCode>,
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
        let invite = format!("{addr}/{}", B64.encode(credentials.secret));
        #[cfg(unix)]
        let local = if addr.ip().is_loopback() {
            crate::local_code::LocalCode::register(&invite).ok()
        } else {
            None
        };
        Ok(Self {
            credentials,
            listener,
            address: addr,
            invite,
            #[cfg(unix)]
            local,
        })
    }

    pub fn local_code(&self) -> Option<&str> {
        #[cfg(unix)]
        {
            self.local.as_ref().map(|record| record.digits.as_str())
        }
        #[cfg(not(unix))]
        {
            None
        }
    }

    /// Keep the bound port, but never reuse an invitation or its lookup file.
    pub fn renew(&mut self) -> Result<()> {
        self.credentials = Credentials::new()?;
        self.invite = format!("{}/{}", self.address, B64.encode(self.credentials.secret));
        #[cfg(unix)]
        if self.address.ip().is_loopback() {
            self.local = crate::local_code::LocalCode::register(&self.invite).ok();
        }
        Ok(())
    }

    pub async fn accept(&mut self, name: String) -> Result<(Connection, Peer)> {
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
                #[cfg(unix)]
                self.local.take();
                return Ok(session);
            }
        }
    }
}

fn parse_invitation(invite: &str) -> Result<(SocketAddr, Secret)> {
    let (address, token) = invite
        .trim()
        .split_once('/')
        .context("Expected the whole invitation, including IP:port/")?;
    let addr = address.parse().context("Invalid invitation address")?;
    let expected = base64::encoded_len(size_of::<Secret>(), false).unwrap();
    let actual = token.chars().count();
    ensure!(
        actual == expected,
        "Received {actual} of {expected} expected invitation token characters. Copy the entire invitation again."
    );
    let bytes = B64.decode(token).context("Invalid invitation token")?;
    let credential = bytes
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid invitation length"))?;
    Ok((addr, credential))
}

pub async fn join(invite: &str, name: String) -> Result<(Connection, Peer)> {
    let invite = invite.trim();
    #[cfg(unix)]
    let local;
    #[cfg(unix)]
    let invite = if invite.len() == 6 && invite.bytes().all(|b| b.is_ascii_digit()) {
        local = crate::local_code::resolve(invite).context(
            "No active local session with this code. Use the same account or the full invitation.",
        )?;
        local.as_str()
    } else {
        invite
    };
    let (addr, secret) = parse_invitation(invite)?;
    timeout(HANDSHAKE, async {
        let raw: Socket = if pipes_enabled() {
            pipe(false)?
        } else {
            let tcp = TcpStream::connect(addr).await?;
            tcp.set_nodelay(true)?;
            Box::new(tcp)
        };
        authenticate(raw, &secret, name).await
    })
    .await
    .context("connection timed out")?
}

fn pipes_enabled() -> bool {
    cfg!(all(target_os = "linux", feature = "test-pipes"))
        && std::env::var_os("TANDEMTYPE_TEST_PIPE_DIR").is_some()
}
#[cfg(all(target_os = "linux", feature = "test-pipes"))]
fn pipe(host: bool) -> Result<Socket> {
    use tokio::net::unix::pipe::OpenOptions;
    let dir = std::path::PathBuf::from(std::env::var_os("TANDEMTYPE_TEST_PIPE_DIR").unwrap());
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

    #[test]
    fn earlier_v3_peers_use_plain_cursors() {
        let peer: Peer = serde_json::from_str(r#"{"version":3,"name":"alice"}"#).unwrap();
        assert!(!peer.insert_cursor);
        let doc = crate::document::Document::host("a🦀").unwrap();
        let msg = crate::protocol::Message::Cursor {
            id: 1,
            point: doc.anchor([0, 1]).unwrap(),
            selection: None,
            insert: false,
        };
        let frame = serde_json::to_value(msg).unwrap();
        assert!(frame.get("insert").is_none());
        assert!(matches!(
            serde_json::from_value(frame).unwrap(),
            crate::protocol::Message::Cursor { insert: false, .. }
        ));
    }

    #[test]
    fn reject_wrapped_or_incomplete_invitations() {
        let token = B64.encode([0xab; 16]);
        let full = format!("127.0.0.1:54321/{token}");
        let wrapped = format!(" {}\r\n  {}\n", &full[..30], &full[30..]);
        assert!(parse_invitation(&wrapped).is_err());
        let error = parse_invitation(&full[..30]).unwrap_err().to_string();
        assert!(error.contains("14 of 22"));
        assert!(!error.contains(&token[..8]));
        assert!(parse_invitation(&format!("{full}more")).is_err());
        assert!(parse_invitation(&full.replace('q', "!")).is_err());
    }
    #[tokio::test]
    async fn verify_both_identities() {
        let host = Credentials::new().unwrap();
        for (secret, success) in [(host.secret, true), ([0; 16], false)] {
            let (a, b) = tokio::io::duplex(32 * 1024);
            let (server, client) = tokio::join!(
                host.accept(Box::new(a), "alice".into()),
                authenticate(Box::new(b), &secret, "bob".into())
            );
            if success {
                assert_eq!(server.unwrap().1.name, "bob");
                assert_eq!(client.unwrap().1.name, "alice");
            } else {
                assert!(server.is_err() && client.is_err());
            }
        }
    }
}
