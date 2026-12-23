#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct sk_socket sk_socket;
sk_socket *sk_connect(const char *host, int port, int udp);
const char *sk_local_address(sk_socket *socket);
int sk_local_port(sk_socket *socket);
int sk_read(sk_socket *socket, void *buffer, int capacity);
int sk_write(sk_socket *socket, const void *bytes, int count);
void sk_close(sk_socket *socket);
void sk_release(sk_socket *socket);
int sk_digest(int sha256, const void *bytes, int count, uint8_t *output);
void sk_event(int64_t id, const void *bytes, int count);
void sk_play(int64_t id, const float *samples);
