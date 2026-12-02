#ifndef CCHIAKI_BRIDGE_H
#define CCHIAKI_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netdb.h>
#include <arpa/inet.h>

#include <chiaki/config.h>
#include <chiaki/common.h>
#include <chiaki/log.h>
#include <chiaki/time.h>
#include <chiaki/base64.h>
#include <chiaki/random.h>
#include <chiaki/audio.h>
#include <chiaki/video.h>
#include <chiaki/controller.h>
#include <chiaki/orientation.h>
#include <chiaki/discovery.h>
#include <chiaki/discoveryservice.h>
#include <chiaki/regist.h>
#include <chiaki/session.h>
#include <chiaki/streamconnection.h>
#include <chiaki/opusdecoder.h>
#include <chiaki/opusencoder.h>
#include <chiaki/remote/holepunch.h>
#include <chiaki/remote/rudp.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Starts a local IPv4 broadcast discovery service across all active UP/RUNNING/BROADCAST interfaces.
 */
ChiakiErrorCode chiaki_swift_discovery_start_ipv4(
    ChiakiDiscoveryService *service,
    ChiakiLog *log,
    uint64_t ping_ms,
    size_t hosts_max,
    uint64_t host_drop_pings,
    ChiakiDiscoveryServiceCb cb,
    void *cb_user
);

/**
 * Starts a local IPv6 multicast (FF02::1) discovery service.
 */
ChiakiErrorCode chiaki_swift_discovery_start_ipv6(
    ChiakiDiscoveryService *service,
    ChiakiLog *log,
    uint64_t ping_ms,
    size_t hosts_max,
    uint64_t host_drop_pings,
    ChiakiDiscoveryServiceCb cb,
    void *cb_user
);

/**
 * Starts a discovery service targeting a specific host IP/hostname (manual host).
 */
ChiakiErrorCode chiaki_swift_discovery_start_host(
    ChiakiDiscoveryService *service,
    ChiakiLog *log,
    const char *host,
    uint64_t ping_ms,
    uint64_t host_drop_pings,
    ChiakiDiscoveryServiceCb cb,
    void *cb_user
);

/**
 * Helper to extract an owned ChiakiEvent copy or read union fields safely from Swift.
 */
typedef struct chiaki_swift_event_snapshot_t {
    ChiakiEventType type;
    ChiakiQuitReason quit_reason;
    char quit_reason_str[512];
    char keyboard_text[1024];
    uint8_t rumble_left;
    uint8_t rumble_right;
    uint8_t trigger_type_left;
    uint8_t trigger_type_right;
    uint8_t trigger_left[10];
    uint8_t trigger_right[10];
    uint8_t led_color[3];
    uint8_t player_index;
    bool login_pin_incorrect;
    bool holepunch_finished;
    ChiakiDualSenseEffectIntensity intensity;
    char server_nickname[0x20];
    int32_t video_fec_frame_index;
    bool video_fec_idr_sent;
    ChiakiRegisteredHost registered_host;
} ChiakiSwiftEventSnapshot;

void chiaki_swift_snapshot_event(const ChiakiEvent *event, ChiakiSwiftEventSnapshot *out);

/**
 * Parses a hex string (like DUID) into bytes. Returns number of bytes written, or -1 on error.
 */
ssize_t chiaki_swift_parse_hex(uint8_t *out, size_t out_capacity, const char *hex_str);

/**
 * Initializes ChiakiConnectInfo and starts ChiakiSession safely with copied C strings/arrays.
 */
ChiakiErrorCode chiaki_swift_session_init_and_configure(
    ChiakiSession *session,
    ChiakiLog *log,
    bool ps5,
    const char *host,
    const uint8_t *regist_key, size_t regist_key_len,
    const uint8_t *morning, size_t morning_len,
    ChiakiConnectVideoProfile video_profile,
    bool video_profile_auto_downgrade,
    ChiakiDisableAudioVideo audio_video_disabled,
    bool enable_keyboard,
    bool enable_dualsense,
    bool auto_regist,
    ChiakiHolepunchSession holepunch_session,
    const uint8_t *psn_account_id, size_t psn_account_id_len,
    double packet_loss_max,
    bool enable_idr_on_fec_failure,
    ChiakiEventCallback event_cb,
    void *event_cb_user,
    ChiakiVideoSampleCallback video_cb,
    void *video_cb_user,
    ChiakiAudioSink audio_sink,
    ChiakiAudioSink haptics_sink,
    ChiakiCtrlDisplaySink display_sink
);

/**
 * Starts registration safely on a background ChiakiRegist instance.
 */
ChiakiErrorCode chiaki_swift_regist_start(
    ChiakiRegist *regist,
    ChiakiLog *log,
    ChiakiTarget target,
    const char *host,
    bool broadcast,
    const char *psn_online_id,
    const uint8_t *psn_account_id, size_t psn_account_id_len,
    uint32_t pin,
    uint32_t console_pin,
    ChiakiRegistCb cb,
    void *cb_user
);

/**
 * Runs the PSN holepunch sequence up to punching the control hole.
 */
ChiakiErrorCode chiaki_swift_holepunch_connect(
    ChiakiHolepunchSession session,
    const uint8_t *duid_bytes,
    size_t duid_len,
    bool ps5,
    ChiakiLog *log
);

#ifdef __cplusplus
}
#endif

#endif // CCHIAKI_BRIDGE_H
