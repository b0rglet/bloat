//! Bound individual merged index segments, not the amount of searchable history.
//! Tantivy requests some complete dictionary/fast-field ranges as contiguous
//! memory. Keeping merge output bounded prevents one corpus-sized allocation.
use std::{collections::HashMap, path::PathBuf};
use tantivy::{
    SegmentMeta,
    merge_policy::{LogMergePolicy, MergeCandidate, MergePolicy},
};

const MERGED_SEGMENT_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Debug)]
pub(super) struct BoundedMergePolicy {
    path: PathBuf,
    normal: LogMergePolicy,
}
impl BoundedMergePolicy {
    pub(super) fn new(path: PathBuf) -> Self {
        Self {
            path,
            normal: LogMergePolicy::default(),
        }
    }
}
impl MergePolicy for BoundedMergePolicy {
    fn compute_merge_candidates(&self, segments: &[SegmentMeta]) -> Vec<MergeCandidate> {
        // Files are authenticated encrypted segment files. Metadata lengths
        // need no plaintext materialization, and include encryption overhead.
        let sizes: HashMap<_, _> = segments
            .iter()
            .map(|segment| {
                let bytes = segment
                    .list_files()
                    .into_iter()
                    .try_fold(0u64, |sum, file| {
                        match std::fs::metadata(self.path.join(file)) {
                            Ok(metadata) => sum.checked_add(metadata.len()),
                            // SegmentMeta lists optional position, norm and
                            // deletion files even when this schema has none.
                            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Some(sum),
                            Err(_) => None,
                        }
                    })
                    .unwrap_or(u64::MAX);
                (segment.id(), bytes)
            })
            .collect();
        let mut result = Vec::new();
        for candidate in self.normal.compute_merge_candidates(segments) {
            let mut group = Vec::new();
            let mut bytes = 0u64;
            for id in candidate.0 {
                let size = sizes.get(&id).copied().unwrap_or(u64::MAX);
                if bytes.saturating_add(size) > MERGED_SEGMENT_BYTES {
                    if group.len() > 1 {
                        result.push(MergeCandidate(std::mem::take(&mut group)));
                    } else {
                        group.clear();
                    }
                    bytes = 0;
                }
                if size <= MERGED_SEGMENT_BYTES {
                    group.push(id);
                    bytes += size;
                }
            }
            if group.len() > 1 {
                result.push(MergeCandidate(group));
            }
        }
        // Rewrite a delete-heavy segment alone when no bounded group included it.
        let grouped: std::collections::HashSet<_> = result.iter().flat_map(|group| group.0.iter().copied()).collect();
        for segment in segments {
            if !grouped.contains(&segment.id()) && segment.num_deleted_docs() > segment.max_doc() / 4 && sizes[&segment.id()] <= MERGED_SEGMENT_BYTES {
                result.push(MergeCandidate(vec![segment.id()]));
            }
        }
        result
    }
}
