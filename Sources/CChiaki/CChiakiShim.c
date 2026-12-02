#include "CChiakiBridge.h"

#include <ifaddrs.h>
#include <net/if.h>
#include <stdlib.h>
#include <string.h>

ChiakiErrorCode chiaki_swift_discovery_start_ipv4(
    ChiakiDiscoveryService *service,
    ChiakiLog *log,
    uint64_t ping_ms,
    size_t hosts_max,
    uint64_t host_drop_pings,
    ChiakiDiscoveryServiceCb cb,
    void *cb_user
) {
    if (!service || !log) return CHIAKI_ERR_INVALID_DATA;

    ChiakiDiscoveryServiceOptions options;
    memset(&options, 0, sizeof(options));
    options.ping_ms = ping_ms;
    options.hosts_max = hosts_max;
    options.host_drop_pings = host_drop_pings;
    options.cb = cb;
    options.cb_user = cb_user;

    struct sockaddr_in in_addr;
    memset(&in_addr, 0, sizeof(in_addr));
    in_addr.sin_family = AF_INET;
    in_addr.sin_addr.s_addr = 0xffffffff;
    struct sockaddr_storage addr;
    memset(&addr, 0, sizeof(addr));
    memcpy(&addr, &in_addr, sizeof(in_addr));
    options.send_addr = &addr;
    options.send_addr_size = sizeof(in_addr);

    struct ifaddrs *local_addrs = NULL;
    uint32_t bcast_list[64];
    size_t bcast_count = 0;

    if (getifaddrs(&local_addrs) == 0) {
        for (struct ifaddrs *cur = local_addrs; cur != NULL; cur = cur->ifa_next) {
            if (!cur->ifa_addr || !cur->ifa_broadaddr) continue;
            if ((cur->ifa_flags & (IFF_UP | IFF_RUNNING | IFF_BROADCAST)) != (IFF_UP | IFF_RUNNING | IFF_BROADCAST)) continue;
            if (cur->ifa_flags & IFF_LOOPBACK) continue;
            if (cur->ifa_addr->sa_family != AF_INET) continue;

            uint32_t baddr = ((struct sockaddr_in *)cur->ifa_broadaddr)->sin_addr.s_addr;
            bool exists = false;
            for (size_t i = 0; i < bcast_count; i++) {
                if (bcast_list[i] == baddr) {
                    exists = true;
                    break;
                }
            }
            if (!exists && bcast_count < 64) {
                bcast_list[bcast_count++] = baddr;
            }
        }
        freeifaddrs(local_addrs);
    }

    if (bcast_count > 0) {
        options.broadcast_addrs = (struct sockaddr_storage *)calloc(bcast_count, sizeof(struct sockaddr_storage));
        if (!options.broadcast_addrs) {
            return CHIAKI_ERR_MEMORY;
        }
        for (size_t i = 0; i < bcast_count; i++) {
            struct sockaddr_in b;
            memset(&b, 0, sizeof(b));
            b.sin_family = AF_INET;
            b.sin_addr.s_addr = bcast_list[i];
            memcpy(&options.broadcast_addrs[i], &b, sizeof(b));
        }
        options.broadcast_num = bcast_count;
    }

    ChiakiErrorCode err = chiaki_discovery_service_init(service, &options, log);
    free(options.broadcast_addrs);
    return err;
}

ChiakiErrorCode chiaki_swift_discovery_start_ipv6(
    ChiakiDiscoveryService *service,
    ChiakiLog *log,
    uint64_t ping_ms,
    size_t hosts_max,
    uint64_t host_drop_pings,
    ChiakiDiscoveryServiceCb cb,
    void *cb_user
) {
    if (!service || !log) return CHIAKI_ERR_INVALID_DATA;

    ChiakiDiscoveryServiceOptions options;
    memset(&options, 0, sizeof(options));
    options.ping_ms = ping_ms;
    options.hosts_max = hosts_max;
    options.host_drop_pings = host_drop_pings;
    options.cb = cb;
    options.cb_user = cb_user;

    struct sockaddr_in6 in6;
    memset(&in6, 0, sizeof(in6));
    in6.sin6_family = AF_INET6;
    inet_pton(AF_INET6, "FF02::1", &in6.sin6_addr);

    struct sockaddr_storage addr;
    memset(&addr, 0, sizeof(addr));
    memcpy(&addr, &in6, sizeof(in6));

    options.send_addr = &addr;
    options.send_addr_size = sizeof(in6);

    return chiaki_discovery_service_init(service, &options, log);
}

ChiakiErrorCode chiaki_swift_discovery_start_host(
    ChiakiDiscoveryService *service,
    ChiakiLog *log,
    const char *host,
    uint64_t ping_ms,
    uint64_t host_drop_pings,
    ChiakiDiscoveryServiceCb cb,
    void *cb_user
) {
    if (!service || !log || !host) return CHIAKI_ERR_INVALID_DATA;

    ChiakiDiscoveryServiceOptions options;
    memset(&options, 0, sizeof(options));
    options.ping_ms = ping_ms;
    options.ping_initial_ms = ping_ms;
    options.hosts_max = 1;
    options.host_drop_pings = host_drop_pings;
    options.cb = cb;
    options.cb_user = cb_user;
    options.send_host = (char *)host;

    struct sockaddr_storage addr;
    memset(&addr, 0, sizeof(addr));
    if (strchr(host, ':') != NULL) {
        addr.ss_family = AF_INET6;
        options.send_addr_size = sizeof(struct sockaddr_in6);
    } else {
        addr.ss_family = AF_INET;
        options.send_addr_size = sizeof(struct sockaddr_in);
    }
    options.send_addr = &addr;

    return chiaki_discovery_service_init(service, &options, log);
}

void chiaki_swift_snapshot_event(const ChiakiEvent *event, ChiakiSwiftEventSnapshot *out) {
    if (!event || !out) return;
    memset(out, 0, sizeof(*out));
    out->type = event->type;
    switch (event->type) {
        case CHIAKI_EVENT_QUIT:
            out->quit_reason = event->quit.reason;
            if (event->quit.reason_str) {
                strncpy(out->quit_reason_str, event->quit.reason_str, sizeof(out->quit_reason_str) - 1);
            }
            break;
        case CHIAKI_EVENT_KEYBOARD_OPEN:
        case CHIAKI_EVENT_KEYBOARD_TEXT_CHANGE:
            if (event->keyboard.text_str) {
                strncpy(out->keyboard_text, event->keyboard.text_str, sizeof(out->keyboard_text) - 1);
            }
            break;
        case CHIAKI_EVENT_RUMBLE:
            out->rumble_left = event->rumble.left;
            out->rumble_right = event->rumble.right;
            break;
        case CHIAKI_EVENT_REGIST:
            out->registered_host = event->host;
            break;
        case CHIAKI_EVENT_TRIGGER_EFFECTS:
            out->trigger_type_left = event->trigger_effects.type_left;
            out->trigger_type_right = event->trigger_effects.type_right;
            memcpy(out->trigger_left, event->trigger_effects.left, sizeof(out->trigger_left));
            memcpy(out->trigger_right, event->trigger_effects.right, sizeof(out->trigger_right));
            break;
        case CHIAKI_EVENT_LED_COLOR:
            memcpy(out->led_color, event->led_state, sizeof(out->led_color));
            break;
        case CHIAKI_EVENT_PLAYER_INDEX:
            out->player_index = event->player_index;
            break;
        case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
            out->login_pin_incorrect = event->login_pin_request.pin_incorrect;
            break;
        case CHIAKI_EVENT_HOLEPUNCH:
            out->holepunch_finished = event->data_holepunch.finished;
            break;
        case CHIAKI_EVENT_HAPTIC_INTENSITY:
        case CHIAKI_EVENT_TRIGGER_INTENSITY:
            out->intensity = event->intensity;
            break;
        case CHIAKI_EVENT_NICKNAME_RECEIVED:
            memcpy(out->server_nickname, event->server_nickname, sizeof(out->server_nickname));
            out->server_nickname[sizeof(out->server_nickname) - 1] = '\0';
            break;
        case CHIAKI_EVENT_VIDEO_FEC_FAILURE:
            out->video_fec_frame_index = event->video_fec_failure.frame_index;
            out->video_fec_idr_sent = event->video_fec_failure.idr_request_sent;
            break;
        default:
            break;
    }
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

ssize_t chiaki_swift_parse_hex(uint8_t *out, size_t out_capacity, const char *hex_str) {
    if (!out || !hex_str) return -1;
    size_t len = strlen(hex_str);
    if ((len % 2) != 0) return -1;
    size_t bytes_needed = len / 2;
    if (bytes_needed > out_capacity) return -1;
    for (size_t i = 0; i < bytes_needed; i++) {
        int hi = hex_nibble(hex_str[i * 2]);
        int lo = hex_nibble(hex_str[i * 2 + 1]);
        if (hi < 0 || lo < 0) return -1;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return (ssize_t)bytes_needed;
}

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
) {
    if (!session || !log) return CHIAKI_ERR_INVALID_DATA;

    ChiakiConnectInfo info;
    memset(&info, 0, sizeof(info));
    info.ps5 = ps5;
    info.host = host;
    if (regist_key && regist_key_len > 0) {
        size_t copy_len = regist_key_len < sizeof(info.regist_key) ? regist_key_len : sizeof(info.regist_key);
        memcpy(info.regist_key, regist_key, copy_len);
    }
    if (morning && morning_len > 0) {
        size_t copy_len = morning_len < sizeof(info.morning) ? morning_len : sizeof(info.morning);
        memcpy(info.morning, morning, copy_len);
    }
    info.video_profile = video_profile;
    info.video_profile_auto_downgrade = video_profile_auto_downgrade;
    info.audio_video_disabled = audio_video_disabled;
    info.enable_keyboard = enable_keyboard;
    info.enable_dualsense = enable_dualsense;
    info.auto_regist = auto_regist;
    info.holepunch_session = holepunch_session;
    info.rudp_sock = NULL;
    if (psn_account_id && psn_account_id_len > 0) {
        size_t copy_len = psn_account_id_len < sizeof(info.psn_account_id) ? psn_account_id_len : sizeof(info.psn_account_id);
        memcpy(info.psn_account_id, psn_account_id, copy_len);
    }
    info.packet_loss_max = packet_loss_max;
    info.enable_idr_on_fec_failure = enable_idr_on_fec_failure;

    ChiakiErrorCode err = chiaki_session_init(session, &info, log);
    if (err != CHIAKI_ERR_SUCCESS) {
        return err;
    }

    chiaki_session_set_event_cb(session, event_cb, event_cb_user);
    chiaki_session_set_video_sample_cb(session, video_cb, video_cb_user);
    chiaki_session_set_audio_sink(session, &audio_sink);
    if (enable_dualsense) {
        chiaki_session_set_haptics_sink(session, &haptics_sink);
    }
    chiaki_session_ctrl_set_display_sink(session, &display_sink);
    return CHIAKI_ERR_SUCCESS;
}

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
) {
    if (!regist || !log || !host) return CHIAKI_ERR_INVALID_DATA;

    ChiakiRegistInfo info;
    memset(&info, 0, sizeof(info));
    info.target = target;
    info.host = host;
    info.broadcast = broadcast;
    info.psn_online_id = psn_online_id;
    if (psn_account_id && psn_account_id_len > 0) {
        size_t copy_len = psn_account_id_len < sizeof(info.psn_account_id) ? psn_account_id_len : sizeof(info.psn_account_id);
        memcpy(info.psn_account_id, psn_account_id, copy_len);
    }
    info.pin = pin;
    info.console_pin = console_pin;
    info.holepunch_info = NULL;
    info.rudp = NULL;

    return chiaki_regist_start(regist, log, &info, cb, cb_user);
}

ChiakiErrorCode chiaki_swift_holepunch_connect(
    ChiakiHolepunchSession session,
    const uint8_t *duid_bytes,
    size_t duid_len,
    bool ps5,
    ChiakiLog *log
) {
    if (!session || !duid_bytes || duid_len == 0) return CHIAKI_ERR_INVALID_DATA;
    ChiakiHolepunchConsoleType console_type = ps5 ? CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS5 : CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS4;

    ChiakiErrorCode err = chiaki_holepunch_upnp_discover(session);
    if (err != CHIAKI_ERR_SUCCESS) {
        CHIAKI_LOGE(log, "holepunch upnp_discover failed: %s", chiaki_error_string(err));
        return err;
    }

    err = chiaki_holepunch_session_create(session);
    if (err != CHIAKI_ERR_SUCCESS) {
        CHIAKI_LOGE(log, "holepunch session_create failed: %s", chiaki_error_string(err));
        return err;
    }

    err = holepunch_session_create_offer(session);
    if (err != CHIAKI_ERR_SUCCESS) {
        CHIAKI_LOGE(log, "holepunch create_offer failed: %s", chiaki_error_string(err));
        return err;
    }

    err = chiaki_holepunch_session_start(session, duid_bytes, console_type);
    if (err != CHIAKI_ERR_SUCCESS) {
        CHIAKI_LOGE(log, "holepunch session_start failed: %s", chiaki_error_string(err));
        return err;
    }

    err = chiaki_holepunch_session_punch_hole(session, CHIAKI_HOLEPUNCH_PORT_TYPE_CTRL);
    if (err != CHIAKI_ERR_SUCCESS) {
        CHIAKI_LOGE(log, "holepunch punch_hole(CTRL) failed: %s", chiaki_error_string(err));
        return err;
    }

    return CHIAKI_ERR_SUCCESS;
}
