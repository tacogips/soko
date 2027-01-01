/* Expose Darwin socket definitions in C11 mode. */
#define _DARWIN_C_SOURCE
#include <stddef.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <sys/proc_info.h>
#include <libproc.h>

_Static_assert(sizeof(struct socket_fdinfo) == LISTENER_SIZE, "socket_fdinfo size");
_Static_assert(_Alignof(struct socket_fdinfo) == 8, "socket_fdinfo alignment");

#define SOCKET_FIELD(member, offset, width) \
    _Static_assert(offsetof(struct socket_fdinfo, psi.member) == (offset), #member " offset"); \
    _Static_assert(sizeof(((struct socket_fdinfo *)0)->psi.member) == (width), #member " width")

SOCKET_FIELD(soi_type, LISTENER_TYPE_AT, 4);
SOCKET_FIELD(soi_protocol, LISTENER_PROTOCOL_AT, 4);
SOCKET_FIELD(soi_family, LISTENER_FAMILY_AT, 4);
SOCKET_FIELD(soi_options, LISTENER_OPTIONS_AT, 2);
SOCKET_FIELD(soi_qlimit, LISTENER_QLIMIT_AT, 2);
SOCKET_FIELD(soi_kind, LISTENER_KIND_AT, 4);
SOCKET_FIELD(soi_proto.pri_tcp.tcpsi_state, LISTENER_STATE_AT, 4);

_Static_assert(PROC_PIDFDSOCKETINFO == LISTENER_FLAVOR, "PROC_PIDFDSOCKETINFO");
_Static_assert(SOCK_STREAM == LISTENER_TYPE, "SOCK_STREAM");
_Static_assert(IPPROTO_TCP == LISTENER_PROTOCOL, "IPPROTO_TCP");
_Static_assert(AF_INET == LISTENER_FAMILY, "AF_INET");
_Static_assert(SO_ACCEPTCONN == LISTENER_OPTION, "SO_ACCEPTCONN");
_Static_assert(SOCKINFO_TCP == LISTENER_KIND, "SOCKINFO_TCP");
_Static_assert(TSI_S_LISTEN == LISTENER_STATE, "TSI_S_LISTEN");

int proc_pidfdinfo(int, int, int, void *, int);
