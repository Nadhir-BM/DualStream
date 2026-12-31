#ifndef DUALSTREAM_CRYPTO_H
#define DUALSTREAM_CRYPTO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Byte span of a single H.264 / HEVC NAL unit inside an Annex-B elementary buffer.
typedef struct DSNALUnitSpan {
    uint32_t offset;
    uint32_t length;
} DSNALUnitSpan;

/// Scans an Annex-B byte buffer for 3-byte (00 00 01) and 4-byte (00 00 00 01) start codes
/// using hardware-accelerated memchr, without heap allocations.
size_t ds_scan_annexb_units(
    const uint8_t *buffer,
    size_t size,
    DSNALUnitSpan *out_spans,
    size_t max_spans
);

/// Compares two runs of bytes: true when every pair is at most `tolerance` apart. Stops at the first block that is not.
bool ds_bytes_match(const uint8_t *a, const uint8_t *b, size_t count, uint8_t tolerance);

/// Mixes `src` into `dst`; `share` goes from 0 (dst kept) to 256 (src copied).
void ds_blend_bytes(uint8_t *dst, const uint8_t *src, size_t count, int32_t share);

/// Reconstructs missing data shards in-place using Cauchy Reed-Solomon erasure coding over GF(2^8)
/// (primitive polynomial 0x11d), accelerated with ARM64 NEON 16-byte vector table lookups.
///
/// @param shard_buffer Contiguous buffer holding (data_shards + parity_shards) shards spaced by `stride`.
/// @param shard_size   Active payload length per shard in bytes.
/// @param stride       Byte distance between consecutive shards (>= shard_size, 16-byte aligned recommended).
/// @param data_shards  Number of source shards (k).
/// @param parity_shards Number of FEC shards (m).
/// @param shard_present Boolean/byte array of length (data_shards + parity_shards): 1 if received, 0 if missing.
/// @return 0 on success, negative value if unrecoverable or invalid parameters.
int ds_reed_solomon_reconstruct(
    uint8_t *shard_buffer,
    size_t shard_size,
    size_t stride,
    uint32_t data_shards,
    uint32_t parity_shards,
    const uint8_t *shard_present
);

/// Encodes `parity_shards` Cauchy Reed-Solomon parity shards from `data_shards` source shards in-place.
/// Parity shards are written at shard indices [data_shards .. data_shards + parity_shards - 1].
int ds_reed_solomon_encode(
    uint8_t *shard_buffer,
    size_t shard_size,
    size_t stride,
    uint32_t data_shards,
    uint32_t parity_shards
);

/// Generates a fresh secp256k1 keypair using system CSPRNG.
/// @param private_key_out 32-byte big-endian private scalar.
/// @param public_key_out  65-byte uncompressed SEC1 public point (0x04 || X32 || Y32).
/// @return 0 on success, negative value on failure.
int ds_secp256k1_generate_keypair(
    uint8_t private_key_out[32],
    uint8_t public_key_out[65]
);

/// Performs secp256k1 ECDH scalar multiplication against a 65-byte uncompressed peer public point,
/// validating curve membership and writing the 32-byte big-endian shared X coordinate.
int ds_secp256k1_compute_shared_secret(
    const uint8_t private_key[32],
    const uint8_t *peer_public_key,
    size_t peer_public_key_len,
    uint8_t shared_secret_out[32]
);

/// Configures a Darwin UDP socket for ultra-low-latency high-bitrate media transport:
/// large 6 MB kernel receive ring, WMM Voice/Interactive QoS marking, low-delay TOS, and optional DF bit.
int ds_tune_realtime_udp_socket(int sockfd, bool dont_fragment);

/// Configures a Darwin TCP control socket (TCP_NODELAY, SO_NOSIGPIPE, keepalive).
int ds_tune_control_tcp_socket(int sockfd);

/// Promotes the calling pthread to Darwin interactive real-time scheduling priority.
void ds_elevate_realtime_thread(const char *thread_label);

/// Checks whether Apple Wireless Direct Link (`awdl0`) is currently up and running,
/// which can cause periodic channel-hopping latency spikes on Wi-Fi if AirDrop/Handoff is active.
bool ds_is_awdl_interface_running(void);

#ifdef __cplusplus
}
#endif

#endif /* DUALSTREAM_CRYPTO_H */
