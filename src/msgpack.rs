//! The small MessagePack subset used by our local notification channel.
//! No maps, extensions, negative numbers or floats cross this boundary.
use anyhow::{Result, bail, ensure};
use serde_json::Value;
use std::io::{Read, Write};

fn bytes<const N: usize>(input: &mut impl Read) -> Result<[u8; N]> {
    let mut buf = [0; N];
    input.read_exact(&mut buf)?;
    Ok(buf)
}

pub fn read(input: &mut impl Read) -> Result<Value> {
    decode(input, 0, &mut (16 * 1024 * 1024))
}

fn decode(input: &mut impl Read, depth: u8, budget: &mut usize) -> Result<Value> {
    ensure!(depth < 12 && *budget > 0, "invalid RPC size or depth");
    *budget -= 1;
    let tag = bytes::<1>(input)?[0];
    let len = match tag {
        0x00..=0x7f => return Ok(tag.into()),
        0xc0 => return Ok(Value::Null),
        0xc2 | 0xc3 => return Ok((tag == 0xc3).into()),
        0xcc => return Ok(bytes::<1>(input)?[0].into()),
        0xcd => return Ok(u16::from_be_bytes(bytes(input)?).into()),
        0xce => return Ok(u32::from_be_bytes(bytes(input)?).into()),
        0xcf => return Ok(u64::from_be_bytes(bytes(input)?).into()),
        0x90..=0x9f => (tag & 15) as usize,
        0xa0..=0xbf => (tag & 31) as usize,
        0xc4 | 0xd9 => bytes::<1>(input)?[0] as usize,
        0xc5 | 0xda | 0xdc => u16::from_be_bytes(bytes(input)?) as usize,
        0xc6 | 0xdb | 0xdd => u32::from_be_bytes(bytes(input)?) as usize,
        _ => bail!("unexpected MessagePack tag {tag:#x}"),
    };
    ensure!(len <= *budget, "oversized RPC message");
    if matches!(tag, 0x90..=0x9f | 0xdc | 0xdd) {
        let mut values = Vec::new();
        for _ in 0..len {
            values.push(decode(input, depth + 1, budget)?);
        }
        Ok(Value::Array(values))
    } else {
        *budget -= len;
        let mut s = vec![0; len];
        input.read_exact(&mut s)?;
        Ok(String::from_utf8(s)?.into())
    }
}

pub fn write(out: &mut impl Write, v: &Value) -> Result<()> {
    match v {
        Value::Null => out.write_all(&[0xc0])?,
        Value::Bool(b) => out.write_all(&[0xc2 + *b as u8])?,
        Value::Number(n) => {
            let n = n
                .as_u64()
                .ok_or_else(|| anyhow::anyhow!("expected unsigned integer"))?;
            if n <= 127 {
                out.write_all(&[n as u8])?;
            } else {
                out.write_all(&[0xcf])?;
                out.write_all(&n.to_be_bytes())?;
            }
        }
        Value::String(s) => {
            out.write_all(&[0xdb])?;
            out.write_all(&u32::try_from(s.len())?.to_be_bytes())?;
            out.write_all(s.as_bytes())?;
        }
        Value::Array(arr) => {
            out.write_all(&[0xdd])?;
            out.write_all(&u32::try_from(arr.len())?.to_be_bytes())?;
            for item in arr {
                write(out, item)?;
            }
        }
        _ => bail!("unexpected RPC value"),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn round_trip() {
        let v = serde_json::json!([2, "tandemtype", ["host", 1234567, true, null, "👋"]]);
        let mut buf = Vec::new();
        write(&mut buf, &v).unwrap();
        assert_eq!(read(&mut buf.as_slice()).unwrap(), v);
        assert!(read(&mut [0xdb, 255, 255, 255, 255].as_slice()).is_err());
        assert!(read(&mut [0x91; 24].as_slice()).is_err());
    }
}
