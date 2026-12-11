// Btrfs on-disk constants, key types, flags, and structure sizes.

pub const superblock_offset_0: u64 = 0x10000; // 64 KiB
pub const superblock_offset_1: u64 = 0x4000000; // 64 MiB
pub const superblock_offset_2: u64 = 0x4000000000; // 256 GiB
pub const superblock_size: usize = 4096;
pub const max_level: u8 = 8; // BTRFS_MAX_LEVEL

pub const superblock_offsets = [3]u64{
    superblock_offset_0,
    superblock_offset_1,
    superblock_offset_2,
};

pub const superblock_magic: [8]u8 = "_BHRfS_M".*;

// Well-known tree and special object IDs.
pub const root_tree_objectid: u64 = 1;
pub const extent_tree_objectid: u64 = 2;
pub const chunk_tree_objectid: u64 = 3;
pub const dev_tree_objectid: u64 = 4;
pub const fs_tree_objectid: u64 = 5;
pub const root_tree_dir_objectid: u64 = 6;
pub const csum_tree_objectid: u64 = 7;
pub const quota_tree_objectid: u64 = 8;
pub const uuid_tree_objectid: u64 = 9;
pub const free_space_tree_objectid: u64 = 10;
pub const block_group_tree_objectid: u64 = 11;
pub const raid_stripe_tree_objectid: u64 = 12;

pub const orphan_objectid: u64 = ~@as(u64, 4); // -5 (BTRFS_ORPHAN_OBJECTID)
pub const tree_log_objectid: u64 = ~@as(u64, 5); // -6 (root of log trees)
pub const data_reloc_tree_objectid: u64 = ~@as(u64, 8); // -9 (DATA_RELOC_TREE)

pub const dev_items_objectid: u64 = 1;
pub const dev_stats_objectid: u64 = 0;
pub const first_chunk_tree_objectid: u64 = 256;
pub const first_free_objectid: u64 = 256;
pub const last_free_objectid: u64 = ~@as(u64, 255); // 0xffffffffffffff00

pub const extent_csum_objectid: u64 = ~@as(u64, 9); // -10
pub const free_space_objectid: u64 = ~@as(u64, 10); // -11

pub const empty_subvol_dir_objectid: u64 = 2;

// Item key types.
pub const inode_item_key: u8 = 1;
pub const inode_ref_key: u8 = 12;
pub const inode_extref_key: u8 = 13;
pub const xattr_item_key: u8 = 24;
pub const verity_desc_item_key: u8 = 36;
pub const verity_merkle_item_key: u8 = 37;
pub const orphan_item_key: u8 = 48;
pub const dir_log_item_key: u8 = 60;
pub const dir_log_index_key: u8 = 72;
pub const dir_item_key: u8 = 84;
pub const dir_index_key: u8 = 96;
pub const extent_data_key: u8 = 108;
pub const extent_csum_key: u8 = 128;
pub const root_item_key: u8 = 132;
pub const root_backref_key: u8 = 144;
pub const root_ref_key: u8 = 156;
pub const extent_item_key: u8 = 168;
pub const metadata_item_key: u8 = 169;
pub const extent_owner_ref_key: u8 = 172;
pub const tree_block_ref_key: u8 = 176;
pub const extent_data_ref_key: u8 = 178;
pub const shared_block_ref_key: u8 = 182;
pub const shared_data_ref_key: u8 = 184;
pub const block_group_item_key: u8 = 192;
pub const free_space_info_key: u8 = 198;
pub const free_space_extent_key: u8 = 199;
pub const free_space_bitmap_key: u8 = 200;
pub const dev_extent_key: u8 = 204;
pub const dev_item_key: u8 = 216;
pub const chunk_item_key: u8 = 228;
pub const raid_stripe_key: u8 = 230;
pub const qgroup_status_key: u8 = 240;
pub const qgroup_info_key: u8 = 242;
pub const qgroup_limit_key: u8 = 244;
pub const qgroup_relation_key: u8 = 246;
pub const persistent_item_key: u8 = 249;
pub const dev_stats_key: u8 = 249;
pub const uuid_key_subvol: u8 = 251;
pub const uuid_key_received_subvol: u8 = 252;
pub const string_item_key: u8 = 253;

// RAID_STRIPE_TREE stripe_extent::encoding values (matching Linux uapi/linux/btrfs_tree.h).
pub const stripe_encoding_none: u8 = 0;
pub const stripe_encoding_raid0: u8 = 1;
pub const stripe_encoding_raid1: u8 = 2;
pub const stripe_encoding_dup: u8 = 3;
pub const stripe_encoding_raid10: u8 = 4;
pub const stripe_encoding_raid5: u8 = 5;
pub const stripe_encoding_raid6: u8 = 6;
pub const stripe_encoding_raid1c3: u8 = 7;
pub const stripe_encoding_raid1c4: u8 = 8;

pub const raid_stripe_hdr_size: usize = 8;
pub const raid_stride_size: usize = 16;

// Maximum uncompressed window per Btrfs compressed regular extent (128 KiB).
pub const max_compressed_extent: u64 = 128 * 1024;

// Checksum algorithms.
pub const csum_type_crc32c: u16 = 0;
pub const csum_type_xxhash: u16 = 1;
pub const csum_type_sha256: u16 = 2;
pub const csum_type_blake2: u16 = 3;

// Compression types.
pub const compress_none: u8 = 0;
pub const compress_zlib: u8 = 1;
pub const compress_lzo: u8 = 2;
pub const compress_zstd: u8 = 3;

// File extent types.
pub const file_extent_inline: u8 = 0;
pub const file_extent_reg: u8 = 1;
pub const file_extent_prealloc: u8 = 2;

// Directory entry file types (btrfs_dir_item.type).
pub const ft_unknown: u8 = 0;
pub const ft_reg_file: u8 = 1;
pub const ft_dir: u8 = 2;
pub const ft_chrdev: u8 = 3;
pub const ft_blkdev: u8 = 4;
pub const ft_fifo: u8 = 5;
pub const ft_sock: u8 = 6;
pub const ft_symlink: u8 = 7;
pub const ft_xattr: u8 = 8;

// POSIX mode bits.
pub const mode_type_mask: u32 = 0o170000;
pub const mode_fifo: u32 = 0o010000;
pub const mode_chrdev: u32 = 0o020000;
pub const mode_dir: u32 = 0o040000;
pub const mode_blkdev: u32 = 0o060000;
pub const mode_reg: u32 = 0o100000;
pub const mode_symlink: u32 = 0o120000;
pub const mode_sock: u32 = 0o140000;

// Block group / chunk flags.
pub const block_group_data: u64 = 1 << 0;
pub const block_group_system: u64 = 1 << 1;
pub const block_group_metadata: u64 = 1 << 2;
pub const block_group_raid0: u64 = 1 << 3;
pub const block_group_raid1: u64 = 1 << 4;
pub const block_group_dup: u64 = 1 << 5;
pub const block_group_raid10: u64 = 1 << 6;
pub const block_group_raid5: u64 = 1 << 7;
pub const block_group_raid6: u64 = 1 << 8;
pub const block_group_raid1c3: u64 = 1 << 9;
pub const block_group_raid1c4: u64 = 1 << 10;

pub const block_group_type_mask: u64 = block_group_data | block_group_system | block_group_metadata;
pub const block_group_profile_mask: u64 =
    block_group_raid0 | block_group_raid1 | block_group_dup | block_group_raid10 |
    block_group_raid5 | block_group_raid6 | block_group_raid1c3 | block_group_raid1c4;

// Superblock compat_ro_flags.
pub const compat_ro_free_space_tree: u64 = 1 << 0;
pub const compat_ro_free_space_tree_valid: u64 = 1 << 1;
pub const compat_ro_verity: u64 = 1 << 2;
pub const compat_ro_block_group_tree: u64 = 1 << 3;
pub const compat_ro_flags_known: u64 =
    compat_ro_free_space_tree |
    compat_ro_free_space_tree_valid |
    compat_ro_verity |
    compat_ro_block_group_tree;

// Superblock incompat_flags.
pub const incompat_mixed_backref: u64 = 1 << 0;
pub const incompat_default_subvol: u64 = 1 << 1;
pub const incompat_mixed_groups: u64 = 1 << 2;
pub const incompat_compress_lzo: u64 = 1 << 3;
pub const incompat_compress_zstd: u64 = 1 << 4;
pub const incompat_big_metadata: u64 = 1 << 5;
pub const incompat_extended_iref: u64 = 1 << 6;
pub const incompat_raid56: u64 = 1 << 7;
pub const incompat_skinny_metadata: u64 = 1 << 8;
pub const incompat_no_holes: u64 = 1 << 9;
pub const incompat_metadata_uuid: u64 = 1 << 10;
pub const incompat_raid1c34: u64 = 1 << 11;
pub const incompat_zoned: u64 = 1 << 12;
pub const incompat_extent_tree_v2: u64 = 1 << 13;
pub const incompat_raid_stripe_tree: u64 = 1 << 14;
pub const incompat_simple_quota: u64 = 1 << 16;
pub const incompat_flags_supported: u64 =
    incompat_mixed_backref |
    incompat_default_subvol |
    incompat_mixed_groups |
    incompat_compress_lzo |
    incompat_compress_zstd |
    incompat_big_metadata |
    incompat_extended_iref |
    incompat_raid56 |
    incompat_skinny_metadata |
    incompat_no_holes |
    incompat_metadata_uuid |
    incompat_raid1c34 |
    incompat_zoned |
    incompat_raid_stripe_tree |
    incompat_simple_quota;

// Header / superblock flags.
pub const header_flag_written: u64 = 1 << 0;
pub const header_flag_reloc: u64 = 1 << 1;
pub const header_backref_rev1: u64 = 1 << 56;

// Inode flags (low 32 bits = RW flags, high 32 bits = RO flags).
pub const inode_nodatasum: u64 = 1 << 0;
pub const inode_nodatacow: u64 = 1 << 1;
pub const inode_readonly: u64 = 1 << 2;
pub const inode_nocompress: u64 = 1 << 3;
pub const inode_prealloc: u64 = 1 << 4;
pub const inode_ro_verity: u64 = 1 << 32;

// Qgroup status flags (btrfs_qgroup_status_item.flags).
pub const qgroup_status_flag_on: u64 = 1 << 0;
pub const qgroup_status_flag_rescan: u64 = 1 << 1;
pub const qgroup_status_flag_inconsistent: u64 = 1 << 2;
pub const qgroup_status_flag_simple_mode: u64 = 1 << 3;

// Qgroup limit flags (btrfs_qgroup_limit_item.flags).
pub const qgroup_limit_max_rfer: u64 = 1 << 0;
pub const qgroup_limit_max_excl: u64 = 1 << 1;
pub const qgroup_limit_rsv_rfer: u64 = 1 << 2;
pub const qgroup_limit_rsv_excl: u64 = 1 << 3;

pub const qgroup_status_item_size: usize = 40;
pub const qgroup_info_item_size: usize = 40;
pub const qgroup_limit_item_size: usize = 40;

// Root flags.
pub const root_subvol_readonly: u64 = 1 << 0;

// Extent item flags.
pub const extent_flag_data: u64 = 1 << 0;
pub const extent_flag_tree_block: u64 = 1 << 1;
pub const block_flag_full_backref: u64 = 1 << 8;

// On-disk structure sizes.
pub const header_size: usize = 101;
pub const disk_key_size: usize = 17;
pub const item_size: usize = 25;
pub const key_ptr_size: usize = 33;
pub const dev_item_size: usize = 98;
pub const root_backup_size: usize = 168;
pub const inode_item_size: usize = 160;
pub const root_item_size_v1: usize = 239;
pub const root_item_size_v2: usize = 439;
pub const dir_item_hdr_size: usize = 30;
pub const inode_ref_hdr_size: usize = 10;
pub const inode_extref_hdr_size: usize = 18;
pub const root_ref_hdr_size: usize = 18;
pub const file_extent_inline_offset: usize = 21;
pub const file_extent_reg_size: usize = 53;
pub const chunk_fixed_size: usize = 48;
pub const stripe_size: usize = 32;
pub const block_group_item_size: usize = 24;
pub const extent_item_size: usize = 24;
pub const tree_block_info_size: usize = 18;
pub const extent_data_ref_size: usize = 28;
pub const free_space_info_size: usize = 8;
pub const dev_extent_size: usize = 48;
