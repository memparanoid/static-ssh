# ============================================================================
# Fully-static (musl) OpenSSH.
#
# Produces statically-linked `sshd`, `sshd-session`, `sshd-auth`, `ssh-keygen`,
# `ssh`, `ssh-keysign` and `scp` with zero dynamic dependencies, from pinned
# openssh-portable source, and beside them `THIRD_PARTY_LICENSES`, the licenses
# of the code linked into them. The binaries run on any Linux of the same
# architecture regardless of what libc, OpenSSL or loader that host has.
#
# NATIVE ONLY. Build this for the architecture you are running on. Building it
# under qemu-user emulation does not work: OpenSSH's configure compiles and
# runs test programs to decide what the platform supports, and under emulation
# those answers are wrong and not even stable between runs — two identical
# runs failed at two different checks (a missing `ssize_t`, and OpenSSL headers
# reported as not matching their own library). CI builds each architecture on
# its own runner for this reason.
#
# Why not `apk add openssh`: that binary links against Alpine's musl loader and
# libcrypto, so it only runs inside an Alpine filesystem.
#
# Why musl and not glibc: a static glibc build silently loses NSS. musl parses
# /etc/passwd itself, and asks nscd first only when a daemon answers on
# /var/run/nscd/socket.
#
# sshd is three binaries: it execs `sshd-session`, which execs `sshd-auth`.
# Both paths are runtime-configurable (`SshdSessionPath`, `SshdAuthPath`), so
# the three can be installed side by side under any directory and pointed at
# from a generated sshd_config.
#
# Build, with a line of `versions`:
#   docker build --build-arg OPENSSH_VERSION=10.6p2 \
#     --build-arg OPENSSH_SHA256=9ae44872… --output type=local,dest=out .
#
# To add a version: take the tarball's SHA256 from the release notes at
# https://www.openssh.com/releasenotes.html (base64 there, hex here) and add
# the line to `versions`.
# ============================================================================

FROM alpine:3.23@sha256:fd791d74b68913cbb027c6546007b3f0d3bc45125f797758156952bc2d6daf40 AS build

# --- version + source SHA256 (the integrity anchor), from `versions` -------
# No defaults: a build that forgot one fails here instead of producing a
# version nobody asked for.
ARG OPENSSH_VERSION
ARG OPENSSH_SHA256
RUN test -n "${OPENSSH_VERSION}" && test -n "${OPENSSH_SHA256}"

# zlib comes from Alpine as a static archive, so it is not built here. It is
# pinned by the image digest above, same as the compiler.
#
# musl-dev carries the libc.a linked in, and third_party/musl-1.2.5 is that
# version's license: another version fails here, and moves both.
RUN apk add --no-cache \
      build-base linux-headers pkgconf 'musl-dev=~1.2.5' \
      zlib-dev zlib-static \
      curl file

WORKDIR /src

# Into a directory of our own rather than the one the tarball names: 10.0p2's
# tarball unpacks to a directory that is not called openssh-10.0p2.
#
# --without-openssl: OpenSSH's own ed25519, curve25519, chacha20-poly1305, the
#   hybrid ML-KEM key exchanges and the hybrid ML-DSA-44 signatures, all from
#   code vendored in its source. No RSA, no ECDSA.
# --with-privsep-user=root: the privsep fork does not drop to an unprivileged
#   uid, so sshd needs no `sshd` entry in passwd. Callers that run it in a
#   namespace with their own user database do not have to declare one.
# --with-privsep-path=/var/empty: an absolute path the caller must provide,
#   owned by root and not writable by anyone else.
# install-nokeys: no host keys are generated here. Every caller makes its own.
# auth-passwd.c: 10.6p2's calls free without including stdlib.h, which GCC 14
#   and later refuse to compile.
RUN curl -fsSLO "https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-${OPENSSH_VERSION}.tar.gz" \
 && echo "${OPENSSH_SHA256}  openssh-${OPENSSH_VERSION}.tar.gz" | sha256sum -c - \
 && mkdir openssh \
 && tar xzf "openssh-${OPENSSH_VERSION}.tar.gz" --strip-components=1 -C openssh \
 && cd openssh \
 && sed -i 's/^#include <stdio.h>$/&\n#include <stdlib.h>/' auth-passwd.c \
 && ./configure LDFLAGS="-static" \
      --prefix=/usr \
      --disable-strip \
      --without-openssl \
      --with-privsep-user=root \
      --with-privsep-path=/var/empty \
 && make -j"$(nproc)" \
 && mkdir -p /out \
 && for binary in sshd sshd-session sshd-auth ssh-keygen ssh ssh-keysign scp; do \
      strip "$binary" && cp "$binary" "/out/$binary"; \
    done

# --- fail the build unless every binary is genuinely static ----------------
# `file` reports musl's default as 'static-pie linked', which the 'static'
# match covers; a dynamic binary says 'dynamically linked'. The case prints
# what it found, so a failure names the link mode instead of just exiting.
RUN for binary in /out/*; do \
      kind=$(file -b "$binary"); \
      case "$kind" in \
        *static*) echo "$binary: $kind" ;; \
        *) echo "not static: $binary: $kind" >&2; exit 1 ;; \
      esac; \
    done

# The build is native, so the binaries run here, and the release sshd prints is
# the cheapest proof the static link produced something executable rather than
# merely well-formed.
RUN /out/sshd -V 2>&1 | grep -E "^OpenSSH_${OPENSSH_VERSION},"

# --- fail the build unless ML-DSA was compiled in --------------------------
# OpenSSH defines USE_MLDSA only when the compiler has the C99 features its
# vendored ML-DSA needs; without them every binary builds, and lacks the
# algorithm.
RUN /out/ssh-keygen -q -t mldsa44-ed25519 -N '' -f /tmp/mldsa \
 && grep -E '^ssh-mldsa44-ed25519(@openssh\.com)? ' /tmp/mldsa.pub

# --- the licenses of what was linked in ------------------------------------
# musl's text is a copy in this repository, since Alpine does not install it.
COPY third_party/ /third_party/

# zlib's license is the first comment of zlib.h; the last grep fails the build
# when that comment is something else.
RUN { \
      echo "== OpenSSH ${OPENSSH_VERSION} =="; echo; \
      cat openssh/LICENCE; \
      echo; echo "== zlib =="; echo; \
      sed -n '1,/\*\//p' /usr/include/zlib.h; \
      echo; echo "== musl 1.2.5 =="; echo; \
      cat /third_party/musl-1.2.5; \
      if grep -rqs --include='*.[ch]' Cryspen openssh; then \
        echo; echo "== libcrux, vendored by OpenSSH =="; echo; \
        cat /third_party/libcrux; \
      fi; \
      if grep -qs libsodium openssh/ed25519.c; then \
        echo; echo "== libsodium, vendored by OpenSSH =="; echo; \
        cat /third_party/libsodium; \
      fi; \
    } > /out/THIRD_PARTY_LICENSES \
 && grep -q 'Jean-loup Gailly and Mark Adler' /out/THIRD_PARTY_LICENSES

# --- export just the binaries and their licenses (--output type=local) -----
FROM scratch AS export
COPY --from=build /out/ /
