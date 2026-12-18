#ifndef CFDPASS_H
#define CFDPASS_H

/// Receives one file descriptor sent with SCM_RIGHTS over a UNIX-domain socket.
/// Returns the descriptor, or -1 with errno set. errno is ENOMSG when the peer
/// closed the socket or sent data without a descriptor.
int cfdpass_receive(int socket);

/// Sends `fd` with SCM_RIGHTS over a UNIX-domain socket. Returns 0, or -1 with errno set.
int cfdpass_send(int socket, int fd);

#endif
