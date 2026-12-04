#ifndef HOSTWRIGHT_SOCKET_SUPPORT_H
#define HOSTWRIGHT_SOCKET_SUPPORT_H

int hw_send_socket_descriptor(int channel, int payload_descriptor);
int hw_receive_socket_descriptor(int channel, int unnamed_unix, int *payload_descriptor);
int hw_is_connected_tcp_socket(int descriptor);
int hw_is_connected_unnamed_unix_socket(int descriptor);

#endif
