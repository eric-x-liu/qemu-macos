# syntax=docker/dockerfile:1

FROM registry.gitlab.com/qemu-project/qemu/qemu/debian:latest AS builder

ARG VERSION_ARG="0.0.0"
ARG QEMU_VERSION="11.1.90"

ARG REIMS_REF="3731afd9b13416a24f74ec27a90b3913aef2dcc0"
ARG REIMS_QEMU_REF="4571bc5fecb039e8cfd6837e077810fbe074e11b"
ARG RUST_TOOLCHAIN="nightly-2026-11-03"

ARG DEBIAN_FRONTEND="noninteractive"
RUN <<EOF_BUILD_DEPS
  set -eu

  apt-get update
  apt-get install --no-install-recommends -y \
    binutils \
    clang \
    cmake \
    dpkg-dev \
    libbz2-dev \
    libdbus-1-dev \
    libdecor-0-dev \
    libdrm-dev \
    libegl-dev \
    libgbm-dev \
    libgl-dev \
    libudev-dev \
    libvulkan-dev \
    libwayland-bin \
    libwayland-dev \
    libx11-dev \
    libxcursor-dev \
    libxext-dev \
    libxfixes-dev \
    libxi-dev \
    libxkbcommon-dev \
    libxrandr-dev \
    libxss-dev \
    libxtst-dev \
    python3-mako \
    python3-yaml \
    rustup

  rustup set profile minimal
  rustup toolchain install "${RUST_TOOLCHAIN}"
  rustup default "${RUST_TOOLCHAIN}"

  rm -rf /var/lib/apt/lists/*
EOF_BUILD_DEPS

WORKDIR /src

ADD --keep-git-dir=true https://github.com/qemus/qemu-render.git#v1.2.0 /src/qemu-render

# Build against the exact virglrenderer revision selected by the latest
# qemu-render master so Reims and the qemu-render runtime stay on the same API.
RUN <<EOF_VIRGL
  set -eu

  qemu_render_commit="$(git -C qemu-render rev-parse HEAD)"
  count="$(grep -Ec '^ARG VIRGL_REF="[0-9a-f]{40}"$' qemu-render/Dockerfile || true)"
  if [ "$count" -ne 1 ]; then
    echo "FAIL: expected exactly one VIRGL_REF in qemu-render Dockerfile, found $count."
    exit 1
  fi

  virgl_ref="$(sed -n 's/^ARG VIRGL_REF="\([0-9a-f]\{40\}\)"$/\1/p' qemu-render/Dockerfile)"

  echo "Using qemu-render commit $qemu_render_commit"
  echo "Using qemu-render virglrenderer commit $virgl_ref"

  git init virglrenderer
  git -C virglrenderer remote add origin https://gitlab.freedesktop.org/virgl/virglrenderer.git
  git -C virglrenderer fetch --depth=1 origin "$virgl_ref"
  git -C virglrenderer checkout --detach FETCH_HEAD

  actual="$(git -C virglrenderer rev-parse HEAD)"
  if [ "$actual" != "$virgl_ref" ]; then
    echo "FAIL: virglrenderer resolved to $actual instead of $virgl_ref."
    exit 1
  fi

  multiarch="$(dpkg-architecture -qDEB_HOST_MULTIARCH)"

  meson setup /build-virgl /src/virglrenderer \
    --buildtype=release \
    --prefix=/usr/local \
    --libdir="lib/${multiarch}" \
    -Dplatforms=egl \
    -Dvenus=true \
    -Drender-server-worker=thread \
    -Dunstable-apis=true \
    -Dtests=false \
    -Dvideo=false

  meson compile -C /build-virgl
  meson install -C /build-virgl
  ldconfig
EOF_VIRGL

RUN <<EOF_SOURCE
  set -eu

  # Pin upstream steelbrain/reims-vgpu and its matching vendor/qemu submodule.
  git init reims
  git -C reims remote add origin https://github.com/steelbrain/reims-vgpu.git
  git -C reims fetch --depth=1 origin "${REIMS_REF}"
  git -C reims checkout --detach FETCH_HEAD

  actual="$(git -C reims rev-parse HEAD)"
  if [ "$actual" != "${REIMS_REF}" ]; then
    echo "FAIL: Reims resolved to $actual instead of ${REIMS_REF}."
    exit 1
  fi

  git -C reims submodule update --init --depth=1 vendor/qemu

  actual="$(git -C reims/vendor/qemu rev-parse HEAD)"
  if [ "$actual" != "${REIMS_QEMU_REF}" ]; then
    echo "FAIL: Reims QEMU resolved to $actual instead of ${REIMS_QEMU_REF}."
    exit 1
  fi

  actual="$(cat reims/vendor/qemu/VERSION)"
  if [ "$actual" != "${QEMU_VERSION}" ]; then
    echo "FAIL: Reims QEMU reports version $actual instead of ${QEMU_VERSION}."
    exit 1
  fi

  # Keep QEMU configure offline after source preparation.
  meson subprojects download --sourcedir reims/vendor/qemu \
    keycodemapdb \
    berkeley-softfloat-3 \
    berkeley-testfloat-3
EOF_SOURCE

# Build libreims_vgpu.a, reims-vgpu.pc, and reims-vgpu-compile via upstream xtask.
RUN <<EOF_REIMS_DIST
  set -eu

  cd /src/reims
  RUSTUP_TOOLCHAIN="${RUST_TOOLCHAIN}" cargo xtask dist

  test -s /src/reims/target/dist-vulkan/lib/libreims_vgpu.a
  test -s /src/reims/target/dist-vulkan/lib/pkgconfig/reims-vgpu.pc
  test -x /src/reims/target/dist-vulkan/bin/reims-vgpu-compile
EOF_REIMS_DIST

# General QEMU compatibility patches maintained by qemu-macos.
COPY patches /tmp/qemu-macos-patches

RUN <<'EOF_PATCHES'
  set -eu

  for patch in /tmp/qemu-macos-patches/*.patch; do
    echo "Applying qemu-macos ${patch##*/}..."
    git -C /src/reims/vendor/qemu apply --recount --check "$patch"
    git -C /src/reims/vendor/qemu apply --recount "$patch"
  done

  git -C /src/reims/vendor/qemu diff --check
EOF_PATCHES

RUN <<'EOF_BUILD'
  set -eu

  mkdir /build /out
  cd /build

  multiarch="$(dpkg-architecture -qDEB_HOST_MULTIARCH)"
  export PKG_CONFIG_PATH="/src/reims/target/dist-vulkan/lib/pkgconfig:/usr/local/lib/${multiarch}/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  export LD_LIBRARY_PATH="/usr/local/lib/${multiarch}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export DEB_CFLAGS_MAINT_APPEND="-ffile-prefix-map=/src/reims=."

  extra_cflags="$(dpkg-buildflags --get CFLAGS) $(dpkg-buildflags --get CPPFLAGS)"
  extra_ldflags="$(dpkg-buildflags --get LDFLAGS)"

  printf 'Debian CFLAGS/CPPFLAGS: %s\n' "$extra_cflags"
  printf 'Debian LDFLAGS: %s\n' "$extra_ldflags"

  /src/reims/vendor/qemu/configure \
    --with-pkgversion="Reims ${VERSION_ARG}" \
    --target-list=x86_64-softmmu \
    --prefix=/usr \
    --libdir="/usr/lib/${multiarch}" \
    --libexecdir=/usr/lib/qemu \
    --sysconfdir=/etc \
    --localstatedir=/var \
    --mandir=/usr/share/man \
    --firmwarepath=/usr/share/qemu:/usr/share/seabios \
    --extra-cflags="$extra_cflags" \
    --extra-ldflags="$extra_ldflags" \
    --audio-drv-list=alsa,oss \
    --disable-af-xdp \
    --disable-blkio \
    --disable-brlapi \
    --disable-cocoa \
    --disable-containers \
    --disable-curl \
    --disable-docs \
    --disable-download \
    --disable-gtk \
    --disable-hvf \
    --disable-install-blobs \
    --disable-jack \
    --disable-libcbor \
    --disable-libiscsi \
    --disable-libnfs \
    --disable-libssh \
    --disable-linux-user \
    --disable-lzo \
    --disable-modules \
    --disable-pa \
    --disable-pipewire \
    --disable-rbd \
    --disable-rdma \
    --disable-relocatable \
    --disable-sdl \
    --disable-snappy \
    --disable-sndio \
    --disable-strip \
    --disable-tools \
    --disable-user \
    --disable-vde \
    --disable-vte \
    --disable-xen \
    --disable-xkbcommon \
    --enable-attr \
    --enable-bpf \
    --enable-bzip2 \
    --enable-cap-ng \
    --enable-capstone \
    --enable-curses \
    --enable-fdt \
    --enable-fuse \
    --enable-gnutls \
    --enable-kvm \
    --enable-libpmem \
    --enable-libusb \
    --enable-libudev \
    --enable-linux-aio \
    --enable-linux-io-uring \
    --enable-nettle \
    --enable-numa \
    --enable-opengl \
    --enable-pixman \
    --enable-png \
    --enable-reims-vgpu \
    --enable-seccomp \
    --enable-slirp \
    --enable-smartcard \
    --enable-spice \
    --enable-system \
    --enable-tcg \
    --enable-usb-redir \
    --enable-vhost-net \
    --enable-vhost-user \
    --enable-vhost-vdpa \
    --enable-virglrenderer \
    --enable-virtfs \
    --enable-vnc \
    --enable-vnc-jpeg \
    --enable-vnc-sasl \
    --enable-zstd

  meson configure /build

  ninja qemu-system-x86_64

  install -Dm755 /build/qemu-system-x86_64 /out/qemu-system-x86_64
  strip --strip-unneeded /out/qemu-system-x86_64

  install -Dm755 /src/reims/target/dist-vulkan/bin/reims-vgpu-compile /out/reims-vgpu-compile
  strip --strip-unneeded /out/reims-vgpu-compile

  install -Dm644 /src/reims/firmware/prebuilt/ReimsGraphics.rom /out/ReimsGraphics.rom

  tar -C /src/reims/guest/prebuilt -czf /out/reims-guest-kexts.tar.gz \
    Graft.kext \
    ReimsGraphics.kext \
    RgfxGate.kext \
    set.toml

  /out/qemu-system-x86_64 --version | grep -F "QEMU emulator version ${QEMU_VERSION}"

  # Reims is compiled into this QEMU binary rather than loaded as a QEMU module.
  /out/qemu-system-x86_64 -device reims-graphics-pci,help >/dev/null 2>&1 || {
    echo "FAIL: reims-graphics-pci is not registered in the built QEMU binary."
    exit 1
  }

  /out/qemu-system-x86_64 -accel help 2>/dev/null | grep -qi kvm || {
    echo "FAIL: KVM acceleration is not available in the built QEMU binary."
    exit 1
  }

  strings /out/qemu-system-x86_64 | grep -Fq '/usr/share/qemu' || {
    echo "FAIL: QEMU was not built with the /usr/share/qemu data path."
    exit 1
  }
EOF_BUILD

# Test the produced executables inside the actual qemux/qemu runtime image.
FROM qemux/qemu:latest AS verify

ARG QEMU_VERSION="11.1.90"

COPY --from=builder /out/qemu-system-x86_64 /tmp/qemu-system-x86_64
COPY --from=builder /out/reims-vgpu-compile /tmp/reims-vgpu-compile
COPY --from=builder /out/ReimsGraphics.rom /tmp/ReimsGraphics.rom
COPY --from=builder /out/reims-guest-kexts.tar.gz /tmp/reims-guest-kexts.tar.gz

RUN <<'EOF_VERIFY'
  set -eu

  binary=/tmp/qemu-system-x86_64
  helper=/tmp/reims-vgpu-compile
  rom=/tmp/ReimsGraphics.rom
  kexts=/tmp/reims-guest-kexts.tar.gz

  for bin in "$binary" "$helper"; do
    echo "Checking shared libraries for ${bin}..."
    deps="$(ldd "$bin" 2>&1)"
    printf '%s\n' "$deps"
    if printf '%s\n' "$deps" | grep -q 'not found'; then
      echo "FAIL: one or more runtime dependencies of ${bin} could not be resolved."
      exit 1
    fi
  done

  LD_BIND_NOW=1 "$binary" --version \
    | grep -F "QEMU emulator version ${QEMU_VERSION}"

  if ! "$binary" -device reims-graphics-pci,help >/tmp/reims-pci-help 2>&1; then
    cat /tmp/reims-pci-help
    echo "FAIL: reims-graphics-pci is not usable in the qemux/qemu runtime."
    exit 1
  fi
  cat /tmp/reims-pci-help

  "$binary" -help >/tmp/qemu-help 2>&1
  grep -F -- "-vnc " /tmp/qemu-help >/dev/null || {
    cat /tmp/qemu-help
    echo "FAIL: VNC server support is missing in the qemux/qemu runtime."
    exit 1
  }

  if ! "$binary" -accel help >/tmp/accel-help 2>&1; then
    cat /tmp/accel-help
    echo "FAIL: QEMU accelerator help failed in the qemux/qemu runtime."
    exit 1
  fi
  grep -i "kvm" /tmp/accel-help || {
    cat /tmp/accel-help
    echo "FAIL: KVM acceleration is missing in the qemux/qemu runtime."
    exit 1
  }

  test -s "$rom"
  sig="$(xxd -p -l 2 "$rom")"
  if [ "$sig" != "55aa" ]; then
    echo "FAIL: ReimsGraphics.rom does not start with the PCI option-ROM signature."
    exit 1
  fi

  tar -tzf "$kexts" | grep -Fx "set.toml" >/dev/null
  tar -tzf "$kexts" | grep -Fx "Graft.kext/Contents/MacOS/Graft" >/dev/null
  tar -tzf "$kexts" | grep -Fx "ReimsGraphics.kext/Contents/MacOS/ReimsGraphics" >/dev/null
  tar -tzf "$kexts" | grep -Fx "RgfxGate.kext/Contents/MacOS/RgfxGate" >/dev/null

  install -Dm755 "$binary" /out/qemu-system-x86_64
  install -Dm755 "$helper" /out/reims-vgpu-compile
  install -Dm644 "$rom" /out/ReimsGraphics.rom
  install -Dm644 "$kexts" /out/reims-guest-kexts.tar.gz
EOF_VERIFY

FROM scratch AS artifact

ARG VERSION_ARG="0.0.0"

LABEL org.opencontainers.image.title="QEMU macOS" \
      org.opencontainers.image.description="QEMU build for running macOS guests with hardware-accelerated graphics." \
      org.opencontainers.image.version="${VERSION_ARG}"

COPY --from=verify /out/qemu-system-x86_64 /usr/bin/qemu-system-x86_64
COPY --from=verify /out/reims-vgpu-compile /usr/bin/reims-vgpu-compile
COPY --from=verify /out/ReimsGraphics.rom /usr/share/qemu/ReimsGraphics.rom
COPY --from=verify /out/reims-guest-kexts.tar.gz /usr/share/qemu/reims-guest-kexts.tar.gz
