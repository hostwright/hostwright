#include "HostwrightSocketSupport.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static const unsigned char descriptor_marker = 0x46;

int hw_is_connected_tcp_socket(int descriptor) {
    struct sockaddr_storage address;
    socklen_t address_length = sizeof(address);
    int type = 0;
    socklen_t type_length = sizeof(type);
    int tcp_option = 0;
    socklen_t option_length = sizeof(tcp_option);
    return getpeername(descriptor, (struct sockaddr *)&address, &address_length) == 0 &&
        (address.ss_family == AF_INET || address.ss_family == AF_INET6) &&
        getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &type_length) == 0 &&
        type == SOCK_STREAM &&
        getsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &tcp_option, &option_length) == 0;
}

static int is_unnamed_unix_address(const struct sockaddr_un *address, socklen_t length) {
    if (length < offsetof(struct sockaddr_un, sun_path) || length > sizeof(*address) ||
        address->sun_family != AF_UNIX) {
        return 0;
    }
    // Darwin can represent an unnamed endpoint as a padded generic sockaddr.
    size_t path_length = length - offsetof(struct sockaddr_un, sun_path);
    for (size_t index = 0; index < path_length; index++) {
        if (address->sun_path[index] != '\0') return 0;
    }
    return 1;
}

int hw_is_connected_unnamed_unix_socket(int descriptor) {
    struct sockaddr_un local_address = {0};
    struct sockaddr_un peer_address = {0};
    socklen_t local_length = sizeof(local_address);
    socklen_t peer_length = sizeof(peer_address);
    int type = 0;
    socklen_t type_length = sizeof(type);
    return getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &type_length) == 0 && type == SOCK_STREAM &&
        getsockname(descriptor, (struct sockaddr *)&local_address, &local_length) == 0 &&
        is_unnamed_unix_address(&local_address, local_length) &&
        getpeername(descriptor, (struct sockaddr *)&peer_address, &peer_length) == 0 &&
        is_unnamed_unix_address(&peer_address, peer_length);
}

int hw_send_socket_descriptor(int channel, int payload_descriptor) {
    unsigned char marker = descriptor_marker;
    struct iovec payload = { .iov_base = &marker, .iov_len = sizeof(marker) };
    union {
        struct cmsghdr alignment;
        unsigned char bytes[CMSG_SPACE(sizeof(int))];
    } ancillary = {0};
    struct msghdr message = {
        .msg_iov = &payload, .msg_iovlen = 1,
        .msg_control = ancillary.bytes, .msg_controllen = sizeof(ancillary.bytes)
    };
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    header->cmsg_len = CMSG_LEN(sizeof(payload_descriptor));
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    memcpy(CMSG_DATA(header), &payload_descriptor, sizeof(payload_descriptor));
    ssize_t written = sendmsg(channel, &message, MSG_DONTWAIT);
    if (written == 1) return 0;
    if (written >= 0) errno = EIO;
    return -1;
}

int hw_receive_socket_descriptor(int channel, int unnamed_unix, int *payload_descriptor) {
    unsigned char marker = 0;
    struct iovec payload = { .iov_base = &marker, .iov_len = sizeof(marker) };
    union {
        struct cmsghdr alignment;
        unsigned char bytes[CMSG_SPACE(16 * sizeof(int))];
    } ancillary = {0};
    struct msghdr message = {
        .msg_iov = &payload, .msg_iovlen = 1,
        .msg_control = ancillary.bytes, .msg_controllen = sizeof(ancillary.bytes)
    };
    ssize_t received = recvmsg(channel, &message, MSG_DONTWAIT);
    if (received < 0) return -1;
    int descriptor = -1;
    int valid = received == 1 && marker == descriptor_marker && !(message.msg_flags & (MSG_CTRUNC | MSG_TRUNC));
    for (struct cmsghdr *header = CMSG_FIRSTHDR(&message); header; header = CMSG_NXTHDR(&message, header)) {
        size_t remaining = message.msg_controllen - (size_t)((unsigned char *)header - ancillary.bytes);
        if (header->cmsg_len < CMSG_LEN(0) || header->cmsg_len > remaining) {
            valid = 0;
            break;
        }
        if (header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS) {
            valid = 0;
            continue;
        }
        size_t length = header->cmsg_len - CMSG_LEN(0);
        if (length != sizeof(int)) valid = 0;
        for (size_t offset = 0; offset + sizeof(int) <= length; offset += sizeof(int)) {
            int candidate;
            memcpy(&candidate, CMSG_DATA(header) + offset, sizeof(candidate));
            if (candidate < 0) {
                valid = 0;
                continue;
            }
            if (descriptor >= 0 || !valid || fcntl(candidate, F_SETFD, FD_CLOEXEC) < 0) {
                close(candidate);
                valid = 0;
            } else {
                descriptor = candidate;
            }
        }
    }
    if (!valid || descriptor < 0 || !(unnamed_unix ? hw_is_connected_unnamed_unix_socket(descriptor) :
                                                      hw_is_connected_tcp_socket(descriptor))) {
        if (descriptor >= 0) close(descriptor);
        errno = EBADMSG;
        return -1;
    }
    *payload_descriptor = descriptor;
    return 0;
}
