// Wrapper functions for liburing inline functions
#define _GNU_SOURCE
#include <signal.h>
#include <fcntl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <liburing.h>

void ublk_io_uring_cqe_seen(struct io_uring *ring, struct io_uring_cqe *cqe) {
    io_uring_cqe_seen(ring, cqe);
}

int ublk_io_uring_peek_cqe(struct io_uring *ring, struct io_uring_cqe **cqe_ptr) {
    return io_uring_peek_cqe(ring, cqe_ptr);
}

int ublk_io_uring_wait_cqe(struct io_uring *ring, struct io_uring_cqe **cqe_ptr) {
    return io_uring_wait_cqe(ring, cqe_ptr);
}
