/* zinc_net.ml for a native run: UDP on 127.0.0.1, ZINC_NET=udp:LOCAL:PEER,
   as zinc.exe does it (host/net_udp.ml). */
#include <netinet/in.h>
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

static int sock = -1;
static struct sockaddr_in peer;

static void open_link(void) {
  int local, remote;
  const char *spec = getenv("ZINC_NET");
  struct sockaddr_in a;
  if (sock >= 0) return;
  if (!spec || sscanf(spec, "udp:%d:%d", &local, &remote) != 2)
    caml_failwith("no network: set ZINC_NET=udp:LOCAL:PEER");
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  peer = a;
  a.sin_port = htons(local);
  peer.sin_port = htons(remote);
  sock = socket(AF_INET, SOCK_DGRAM, 0);
  if (bind(sock, (struct sockaddr *)&a, sizeof a)) caml_failwith("bind");
}

value zinc_net_send(value buf, value len) {
  open_link();
  sendto(sock, Bytes_val(buf), Long_val(len), 0, (struct sockaddr *)&peer, sizeof peer);
  return Val_unit;
}

value zinc_net_time_ms(value unit) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return Val_long((t.tv_sec * 1000 + t.tv_nsec / 1000000) & 0x3FFFFFFF);
}

value zinc_net_receive(value buf, value timeout_ms) {
  fd_set set;
  struct timeval t = { Long_val(timeout_ms) / 1000, (Long_val(timeout_ms) % 1000) * 1000 };
  long n;
  /* As zinc.exe: the last four bytes of the buffer get the time. */
  long room = caml_string_length(buf) - 4;
  open_link();
  FD_ZERO(&set);
  FD_SET(sock, &set);
  n = select(sock + 1, &set, NULL, NULL, &t) <= 0 ? 0 : recv(sock, Bytes_val(buf), room, 0);
  long now = Long_val(zinc_net_time_ms(Val_unit));
  for (int k = 0; k < 4; k++) Byte(buf, room + k) = (now >> (8 * k)) & 0xff;
  return Val_long(n < 0 ? 0 : n);
}

value zinc_net_entropy(value buf) {
  if (getentropy(Bytes_val(buf), caml_string_length(buf))) caml_failwith("getentropy");
  return Val_unit;
}
