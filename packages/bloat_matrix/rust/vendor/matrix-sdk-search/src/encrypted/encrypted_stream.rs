// Copyright 2015 The adb-remote-control Developers
// Copyright 2025 The Matrix.org Foundation C.I.C.
// Modified for Bloat. Licensed under the Apache License, Version 2.0.
// SPDX-License-Identifier: Apache-2.0

//! Authenticated fixed-size index blocks. Opening a segment reads only its
//! header/footer; a range read authenticates and decrypts the blocks it touches.
//! Plaintext never goes to a file or to an entire-segment staging buffer.

use aes::{
    Aes256,
    cipher::{KeyInit, KeyIvInit, StreamCipher, StreamCipherSeek},
};
use hmac::{Hmac, Mac};
use rand::{Rng, rng};
use sha2::Sha256;
use std::{
    fmt,
    io::{self, Write},
    ops::Range,
    sync::Arc,
};
use tantivy::{
    HasLen,
    directory::{AntiCallToken, FileHandle, OwnedBytes, TerminatingWrite},
};
use zeroize::{Zeroize, Zeroizing};

type Cipher = ctr::Ctr128BE<Aes256>;
type Authentication = Hmac<Sha256>;
const MAGIC: &[u8; 8] = b"BLTIDX02";
pub(crate) const BLOCK_BYTES: usize = 64 * 1024;
const HEADER_BYTES: usize = 24;
const TAG_BYTES: usize = 32;
const FOOTER_BYTES: usize = 8 + TAG_BYTES;

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "Invalid authenticated index block",
    )
}
fn authentication(
    key: &[u8],
    domain: &[u8],
    path: &[u8],
    header: &[u8],
) -> io::Result<Authentication> {
    let mut mac = <Authentication as KeyInit>::new_from_slice(key).map_err(|_| invalid())?;
    mac.update(domain);
    mac.update(&(path.len() as u64).to_le_bytes());
    mac.update(path);
    mac.update(header);
    Ok(mac)
}
fn chunk_authentication(
    key: &[u8],
    path: &[u8],
    header: &[u8],
    index: u64,
    length: usize,
    ciphertext: &[u8],
) -> io::Result<Authentication> {
    let mut mac = authentication(key, b"Bloat index chunk v2", path, header)?;
    mac.update(&index.to_le_bytes());
    mac.update(&(length as u64).to_le_bytes());
    mac.update(ciphertext);
    Ok(mac)
}
fn footer_authentication(
    key: &[u8],
    path: &[u8],
    header: &[u8],
    length: u64,
) -> io::Result<Authentication> {
    let mut mac = authentication(key, b"Bloat index footer v2", path, header)?;
    mac.update(&length.to_le_bytes());
    Ok(mac)
}

/// Tantivy terminates an immutable output before publishing it. One incomplete
/// block stays in memory until terminate; flushing never publishes an incomplete
/// file. Both explicit finalization and its underlying I/O errors are propagated.
pub(crate) struct EncryptedWriter<W: Write + Send + Sync> {
    writer: W,
    cipher: Cipher,
    mac_key: Zeroizing<Vec<u8>>,
    path: Vec<u8>,
    header: [u8; HEADER_BYTES],
    buffer: Zeroizing<Vec<u8>>,
    length: u64,
    blocks: u64,
    finalized: bool,
    failed: bool,
}
impl<W: Write + Send + Sync> EncryptedWriter<W> {
    pub(crate) fn new(mut writer: W, key: &[u8], mac_key: &[u8], path: &[u8]) -> io::Result<Self> {
        let mut header = [0; HEADER_BYTES];
        header[..MAGIC.len()].copy_from_slice(MAGIC);
        rng().fill_bytes(&mut header[MAGIC.len()..]);
        let cipher = Cipher::new_from_slices(key, &header[MAGIC.len()..]).map_err(|_| invalid())?;
        writer.write_all(&header)?;
        Ok(Self {
            writer,
            cipher,
            mac_key: Zeroizing::new(mac_key.to_vec()),
            path: path.to_vec(),
            header,
            buffer: Zeroizing::new(Vec::with_capacity(BLOCK_BYTES)),
            length: 0,
            blocks: 0,
            finalized: false,
            failed: false,
        })
    }
    fn write_block(&mut self) -> io::Result<()> {
        if self.buffer.is_empty() {
            return Ok(());
        }
        self.cipher
            .try_apply_keystream(&mut self.buffer)
            .map_err(|_| invalid())?;
        let tag = chunk_authentication(
            &self.mac_key,
            &self.path,
            &self.header,
            self.blocks,
            self.buffer.len(),
            &self.buffer,
        )?
        .finalize()
        .into_bytes();
        self.writer.write_all(&self.buffer)?;
        self.writer.write_all(tag.as_slice())?;
        self.blocks += 1;
        self.buffer.zeroize();
        self.buffer.clear();
        Ok(())
    }
    pub(crate) fn finalize(&mut self) -> io::Result<()> {
        if self.finalized {
            return Ok(());
        }
        if self.failed {
            return Err(invalid());
        }
        self.failed = true;
        self.write_block()?;
        let tag = footer_authentication(&self.mac_key, &self.path, &self.header, self.length)?
            .finalize()
            .into_bytes();
        self.writer.write_all(&self.length.to_le_bytes())?;
        self.writer.write_all(tag.as_slice())?;
        self.writer.flush()?;
        self.finalized = true;
        self.failed = false;
        Ok(())
    }
}
impl<W: Write + Send + Sync> Write for EncryptedWriter<W> {
    fn write(&mut self, mut bytes: &[u8]) -> io::Result<usize> {
        if self.finalized || self.failed {
            return Err(invalid());
        }
        let accepted = bytes.len();
        self.length = self
            .length
            .checked_add(accepted as u64)
            .ok_or_else(invalid)?;
        while !bytes.is_empty() {
            let count = bytes.len().min(BLOCK_BYTES - self.buffer.len());
            self.buffer.extend_from_slice(&bytes[..count]);
            bytes = &bytes[count..];
            if self.buffer.len() == BLOCK_BYTES
                && let Err(error) = self.write_block()
            {
                self.failed = true;
                return Err(error);
            }
        }
        Ok(accepted)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.writer.flush()
    }
}
impl<W: TerminatingWrite + Send + Sync> TerminatingWrite for EncryptedWriter<W> {
    fn terminate_ref(&mut self, token: AntiCallToken) -> io::Result<()> {
        self.finalize()?;
        self.writer.terminate_ref(token)
    }
}
impl<W: Write + Send + Sync> Drop for EncryptedWriter<W> {
    fn drop(&mut self) {
        if !self.finalized && !self.failed {
            let _ = self.finalize();
        }
    }
}

/// Authenticated random access over the ciphertext mmap. Internal scratch is
/// one block; only the requested result range is materialized for Tantivy.
pub(crate) struct EncryptedFileHandle {
    source: Arc<dyn FileHandle>,
    key: Zeroizing<Vec<u8>>,
    mac_key: Zeroizing<Vec<u8>>,
    path: Vec<u8>,
    header: [u8; HEADER_BYTES],
    length: usize,
}
impl fmt::Debug for EncryptedFileHandle {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EncryptedFileHandle")
            .field("length", &self.length)
            .finish_non_exhaustive()
    }
}
impl EncryptedFileHandle {
    pub(crate) fn new(
        source: Arc<dyn FileHandle>,
        key: &[u8],
        mac_key: &[u8],
        path: &[u8],
    ) -> io::Result<Self> {
        if source.len() < HEADER_BYTES + FOOTER_BYTES {
            return Err(invalid());
        }
        let mut header = [0; HEADER_BYTES];
        header.copy_from_slice(source.read_bytes(0..HEADER_BYTES)?.as_slice());
        if &header[..MAGIC.len()] != MAGIC {
            return Err(invalid());
        }
        let footer = source.read_bytes(source.len() - FOOTER_BYTES..source.len())?;
        let length = u64::from_le_bytes(footer[..8].try_into().map_err(|_| invalid())?);
        footer_authentication(mac_key, path, &header, length)?
            .verify_slice(&footer[8..])
            .map_err(|_| invalid())?;
        let length = usize::try_from(length).map_err(|_| invalid())?;
        let blocks = length.div_ceil(BLOCK_BYTES);
        let encoded = blocks
            .checked_mul(TAG_BYTES)
            .and_then(|size| size.checked_add(length))
            .and_then(|size| size.checked_add(HEADER_BYTES + FOOTER_BYTES))
            .ok_or_else(invalid)?;
        if encoded != source.len() {
            return Err(invalid());
        }
        Ok(Self {
            source,
            key: Zeroizing::new(key.to_vec()),
            mac_key: Zeroizing::new(mac_key.to_vec()),
            path: path.to_vec(),
            header,
            length,
        })
    }
}
impl HasLen for EncryptedFileHandle {
    fn len(&self) -> usize {
        self.length
    }
}
impl FileHandle for EncryptedFileHandle {
    fn read_bytes(&self, range: Range<usize>) -> io::Result<OwnedBytes> {
        if range.start > range.end || range.end > self.length {
            return Err(invalid());
        }
        if range.is_empty() {
            return Ok(OwnedBytes::empty());
        }
        let mut output = Vec::with_capacity(range.len());
        for index in range.start / BLOCK_BYTES..=(range.end - 1) / BLOCK_BYTES {
            let start = index * BLOCK_BYTES;
            let length = BLOCK_BYTES.min(self.length - start);
            let encrypted_start = HEADER_BYTES + index * (BLOCK_BYTES + TAG_BYTES);
            let encoded = self
                .source
                .read_bytes(encrypted_start..encrypted_start + length + TAG_BYTES)?;
            let (ciphertext, tag) = encoded.split_at(length);
            chunk_authentication(
                &self.mac_key,
                &self.path,
                &self.header,
                index as u64,
                length,
                ciphertext,
            )?
            .verify_slice(tag)
            .map_err(|_| invalid())?;
            let mut plaintext = Zeroizing::new(ciphertext.to_vec());
            let mut cipher = Cipher::new_from_slices(&self.key, &self.header[MAGIC.len()..])
                .map_err(|_| invalid())?;
            cipher.try_seek(start as u64).map_err(|_| invalid())?;
            cipher
                .try_apply_keystream(&mut plaintext)
                .map_err(|_| invalid())?;
            let from = range.start.saturating_sub(start);
            let to = (range.end - start).min(length);
            output.extend_from_slice(&plaintext[from..to]);
        }
        Ok(OwnedBytes::new(output))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tantivy::directory::FileSlice;
    fn encrypted(bytes: &[u8]) -> Vec<u8> {
        let mut output = Vec::new();
        let mut writer =
            EncryptedWriter::new(&mut output, &[7; 32], &[9; 32], b"fixture.term").unwrap();
        for chunk in bytes.chunks(117) {
            writer.write_all(chunk).unwrap();
        }
        writer.finalize().unwrap();
        drop(writer);
        output
    }
    fn reader(bytes: Vec<u8>, path: &[u8]) -> io::Result<EncryptedFileHandle> {
        EncryptedFileHandle::new(Arc::new(FileSlice::from(bytes)), &[7; 32], &[9; 32], path)
    }
    #[test]
    fn random_ranges_preserve_bytes_across_block_boundaries() {
        let input: Vec<_> = (0..BLOCK_BYTES * 3 + 11)
            .map(|index| (index % 251) as u8)
            .collect();
        let handle = reader(encrypted(&input), b"fixture.term").unwrap();
        for range in [
            0..1,
            16..23,
            BLOCK_BYTES - 5..BLOCK_BYTES + 7,
            BLOCK_BYTES * 2 + 1..input.len(),
            0..input.len(),
            input.len()..input.len(),
        ] {
            assert_eq!(
                handle.read_bytes(range.clone()).unwrap().as_slice(),
                &input[range]
            );
        }
        assert_eq!(reader(encrypted(&[]), b"fixture.term").unwrap().len(), 0);
    }
    #[test]
    fn authenticates_iv_path_total_length_chunk_order_and_ciphertext() {
        let original = encrypted(&vec![3; BLOCK_BYTES * 3]);
        for offset in [
            8,
            HEADER_BYTES,
            HEADER_BYTES + BLOCK_BYTES,
            original.len() - FOOTER_BYTES,
            original.len() - 1,
        ] {
            let mut changed = original.clone();
            changed[offset] ^= 1;
            let result = reader(changed, b"fixture.term")
                .and_then(|handle| handle.read_bytes(0..handle.len()));
            assert!(result.is_err(), "tampering offset {offset} was accepted");
        }
        assert!(reader(original.clone(), b"other.term").is_err());
        let mut reordered = original.clone();
        for index in 0..BLOCK_BYTES + TAG_BYTES {
            reordered.swap(
                HEADER_BYTES + index,
                HEADER_BYTES + BLOCK_BYTES + TAG_BYTES + index,
            );
        }
        assert!(
            reader(reordered, b"fixture.term")
                .unwrap()
                .read_bytes(0..1)
                .is_err()
        );
        let mut truncated = original;
        truncated.remove(HEADER_BYTES);
        assert!(reader(truncated, b"fixture.term").is_err());
    }
    #[derive(Debug)]
    struct Counted {
        bytes: FileSlice,
        maximum: Arc<AtomicUsize>,
    }
    impl HasLen for Counted {
        fn len(&self) -> usize {
            self.bytes.len()
        }
    }
    impl FileHandle for Counted {
        fn read_bytes(&self, range: Range<usize>) -> io::Result<OwnedBytes> {
            self.maximum.fetch_max(range.len(), Ordering::SeqCst);
            self.bytes.read_bytes_slice(range)
        }
    }
    #[test]
    fn opening_large_file_and_reading_small_range_never_reads_entire_segment() {
        let maximum = Arc::new(AtomicUsize::new(0));
        let source = Counted {
            bytes: FileSlice::from(encrypted(&vec![4; 20 * 1024 * 1024])),
            maximum: maximum.clone(),
        };
        let handle =
            EncryptedFileHandle::new(Arc::new(source), &[7; 32], &[9; 32], b"fixture.term")
                .unwrap();
        assert!(maximum.load(Ordering::SeqCst) <= FOOTER_BYTES);
        assert_eq!(
            handle
                .read_bytes(11 * 1024 * 1024..11 * 1024 * 1024 + 33)
                .unwrap()
                .as_slice(),
            &[4; 33]
        );
        assert!(maximum.load(Ordering::SeqCst) <= BLOCK_BYTES + TAG_BYTES);
    }

    #[test]
    fn termination_propagates_underlying_durability_failure() {
        struct FailingSync {
            syncs: Arc<AtomicUsize>,
        }
        impl Write for FailingSync {
            fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
                Ok(bytes.len())
            }
            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }
        impl TerminatingWrite for FailingSync {
            fn terminate_ref(&mut self, _: AntiCallToken) -> io::Result<()> {
                self.syncs.fetch_add(1, Ordering::SeqCst);
                Err(io::Error::other("fixture sync failure"))
            }
        }
        let syncs = Arc::new(AtomicUsize::new(0));
        let mut writer = EncryptedWriter::new(
            FailingSync {
                syncs: syncs.clone(),
            },
            &[7; 32],
            &[9; 32],
            b"fixture.term",
        )
        .unwrap();
        writer.write_all(b"an incomplete block").unwrap();
        assert_eq!(
            writer.terminate().unwrap_err().to_string(),
            "fixture sync failure"
        );
        assert_eq!(syncs.load(Ordering::SeqCst), 1);
    }
}
