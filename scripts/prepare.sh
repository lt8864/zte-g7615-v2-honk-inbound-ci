#!/usr/bin/env bash
# Prepare a ZWRT tree for ZTE G7615 + G7615V2 + honk-inbound (source build).
# Inputs (env): OPENWRT_DIR, HONK_SRC, PKGS_DIR, CONFIG_SEED, OVERLAY_DIR, META_DIR,
#               DISABLE_FLOW_OFFLOAD (true/false)
set -euo pipefail

: "${OPENWRT_DIR:?}" "${HONK_SRC:?}" "${PKGS_DIR:?}" "${CONFIG_SEED:?}" "${OVERLAY_DIR:?}"
META_DIR="${META_DIR:-$OPENWRT_DIR/../artifacts-meta}"
mkdir -p "$META_DIR"
export GIT_TERMINAL_PROMPT=0

cd "$OPENWRT_DIR"

# --- 1. Fail fast: profile and package definitions must exist ---
for dev in zte_g7615 zte_g7615v2; do
  if ! grep -Rqs "define Device/${dev}$" target/linux/zte/image/ 2>/dev/null; then
    echo "::error::Device/${dev} not found in target/linux/zte/image (wrong repo/branch?)."
    echo "G7615-family profiles present (do NOT substitute g7615a/g7615av5):"
    grep -rhoE 'define Device/[A-Za-z0-9_-]*g7615[A-Za-z0-9_-]*' \
      target/linux/zte/image/ 2>/dev/null | sort -u || true
    exit 1
  fi
done
# honk-inbound 源码与 daeuniverse 包定义必须齐全；native-ui 靠
# ci/fetch-doona.sh 拉 pins.env 锁定的 doona 并嵌入，缺了就不是 honk+doona。
test -f "$HONK_SRC/Cargo.toml"
test -f "$HONK_SRC/ci/fetch-doona.sh"
test -f "$HONK_SRC/.github/ci/pins.env"
for name in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf-builtin; do
  test -f "$PKGS_DIR/$name/Makefile"
done
grep -m1 '^version' "$HONK_SRC/Cargo.toml" || true

# --- 2. Feeds (ZWRT feeds.conf.default 已锁定 commit，不要改成浮动分支) ---
./scripts/feeds update -a
./scripts/feeds install -a

# feed 里若也有 honk/luci-app-honk，删符号链接，避免选到 feed 版而非注入版。
for name in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf vmlinux-btf-builtin; do
  find package/feeds -maxdepth 2 -name "$name" -type l -delete 2>/dev/null || true
done

# --- 3. Inject packages ---
# daeuniverse 包定义只注入四个；honk-inbound 源码放 package/daeuniverse/honk/src
# （包 Makefile 的 HONK_SRC 预期位置），doona 由 native-ui 内嵌。
mkdir -p package/daeuniverse
for name in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf-builtin; do
  rm -rf "package/daeuniverse/$name"
  cp -a "$PKGS_DIR/$name" "package/daeuniverse/$name"
done
mkdir -p package/daeuniverse/honk/src
rsync -a --exclude .git "$HONK_SRC/" package/daeuniverse/honk/src/

# --- 4. Kernel fragment: ZWRT 默认 config-7.3 没有 DEBUG_INFO_BTF/FUNCTION_TRACER ---
# honk 是 CO-RE eBPF，没有 BTF 直接起不来。种子 config 的 CONFIG_KERNEL_* 与
# 这里的 fragment 双写，kernel prepare 后再由 verify-kernel.sh 查生成结果。
set_kernel_symbol() {
  local file="$1" sym="$2" val="$3"
  if grep -qE "^(# )?${sym}(=| is not set)" "$file"; then
    if [ "$val" = "n" ]; then
      sed -i -E "s@^(# )?${sym}(=.*| is not set)@# ${sym} is not set@" "$file"
    else
      sed -i -E "s@^(# )?${sym}(=.*| is not set)@${sym}=${val}@" "$file"
    fi
  elif [ "$val" = "n" ]; then
    echo "# ${sym} is not set" >> "$file"
  else
    echo "${sym}=${val}" >> "$file"
  fi
}

shopt -s nullglob
kernel_configs=(target/linux/zte/config-* target/linux/zte/*/config-*)
if [ "${#kernel_configs[@]}" -eq 0 ]; then
  echo "::warning::No target/linux/zte/**/config-* found; verify-kernel.sh will check the result."
else
  for f in "${kernel_configs[@]}"; do
    [ -f "$f" ] || continue
    echo "kernel fragment: $f"
    for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_BPF_JIT CONFIG_CGROUP_BPF \
               CONFIG_NET_SCHED CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS \
               CONFIG_NET_EGRESS CONFIG_NET_NS CONFIG_BPF_EVENTS \
               CONFIG_DEBUG_INFO CONFIG_DEBUG_INFO_BTF \
               CONFIG_FUNCTION_TRACER CONFIG_DYNAMIC_FTRACE; do
      set_kernel_symbol "$f" "$sym" y
    done
    set_kernel_symbol "$f" CONFIG_DEBUG_INFO_REDUCED n
  done
  # 提前暴露 fragment 没改到的问题，别等 toolchain 编完才在 verify 阶段发现。
  echo "kernel fragment BPF/BTF symbols after edit:"
  grep -H -E '^CONFIG_(DEBUG_INFO|DEBUG_INFO_BTF|FUNCTION_TRACER|DYNAMIC_FTRACE|BPF|BPF_SYSCALL|BPF_JIT|CGROUP_BPF)=' \
    "${kernel_configs[@]}" || true
  if ! grep -qsx 'CONFIG_DEBUG_INFO_BTF=y' "${kernel_configs[@]}"; then
    echo "::error::CONFIG_DEBUG_INFO_BTF=y not present in any zte kernel fragment after edit"
    exit 1
  fi
fi

# --- 5. Files overlay: bpffs 开机挂载 + (可选) 关闭 flow offload ---
mkdir -p files
cp -a "$OVERLAY_DIR/." files/
chmod +x files/etc/init.d/bpffs 2>/dev/null || true
if [ "${DISABLE_FLOW_OFFLOAD:-true}" = "true" ]; then
  chmod +x files/etc/uci-defaults/99-honk-flow-offload 2>/dev/null || true
  echo "overlay: bpffs init + disable flow_offloading on first boot"
else
  rm -f files/etc/uci-defaults/99-honk-flow-offload
  echo "overlay: bpffs init only; flow offloading left at ZWRT default (test honk carefully)"
fi

# --- 6. Config seed + defconfig + assertions ---
cp "$CONFIG_SEED" .config
make defconfig

fail=0
for sym in \
  CONFIG_TARGET_zte \
  CONFIG_TARGET_zte_zx279133 \
  CONFIG_TARGET_MULTI_PROFILE \
  CONFIG_TARGET_PER_DEVICE_ROOTFS \
  CONFIG_TARGET_DEVICE_zte_zx279133_DEVICE_zte_g7615 \
  CONFIG_TARGET_DEVICE_zte_zx279133_DEVICE_zte_g7615v2 \
  CONFIG_DEVEL \
  CONFIG_CCACHE \
  CONFIG_PACKAGE_honk \
  CONFIG_PACKAGE_luci-app-honk \
  CONFIG_PACKAGE_vmlinux-btf-builtin \
  CONFIG_PACKAGE_kmod-sched-core \
  CONFIG_PACKAGE_kmod-sched-bpf \
  CONFIG_PACKAGE_kmod-veth \
  CONFIG_KERNEL_DEBUG_INFO_BTF
do
  if ! grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y was dropped by defconfig (unmet dependency or wrong feed/profile)."
    grep -E "^#? ?${sym}(=| is not set)" .config || true
    fail=1
  fi
done

# honk 的 control.sh 会拒绝与 dae/daed/mihomo/sing-box 等冲突进程同跑；
# 固件里就不该默认带它们。
for sym in CONFIG_PACKAGE_dae CONFIG_PACKAGE_daed \
           CONFIG_PACKAGE_mihomo CONFIG_PACKAGE_sing-box; do
  if grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y conflicts with honk; remove it from the config seed/defaults."
    fail=1
  fi
done

# run #1 教训：firewall(fw3) 与 firewall4 同时 =y 时，defconfig 不报错，
# 要等 target/linux install 组装 rootfs 时 apk 才因 uci-firewall 冲突失败，
# 白烧近 2 小时。必须在 prepare 阶段就断言：只要 firewall4，不要 fw3。
grep -E '^(# )?CONFIG_(PACKAGE_firewall|PACKAGE_firewall4|DEFAULT_firewall|DEFAULT_firewall4)(=| is not set)' .config || true
if ! grep -qx 'CONFIG_PACKAGE_firewall4=y' .config; then
  echo "::error::CONFIG_PACKAGE_firewall4=y missing after defconfig."
  fail=1
fi
if grep -qx 'CONFIG_PACKAGE_firewall=y' .config; then
  echo "::error::CONFIG_PACKAGE_firewall=y (fw3) selected alongside firewall4; both provide uci-firewall and apk rootfs assembly will fail at target/install."
  fail=1
fi

# run #3 教训：DEVICE_PACKAGES 含 ip-full（MODULE_DEFAULT_ip-full=y），
# 全局默认 ip-tiny=y，两者都 PROVIDES ip 且互相 conflicts，同样要等
# target/linux install 组装 rootfs 时 apk 才失败。prepare 阶段断言：
# 只要 ip-full，不要 ip-tiny。
grep -E '^(# )?CONFIG_(PACKAGE_ip-full|PACKAGE_ip-tiny|MODULE_DEFAULT_ip-full)(=| is not set)' .config || true
if ! grep -qx 'CONFIG_PACKAGE_ip-full=y' .config; then
  echo "::error::CONFIG_PACKAGE_ip-full=y missing after defconfig (device packages require ip-full)."
  fail=1
fi
if grep -qx 'CONFIG_PACKAGE_ip-tiny=y' .config; then
  echo "::error::CONFIG_PACKAGE_ip-tiny=y selected alongside device ip-full; both provide ip and apk rootfs assembly will fail at target/install."
  fail=1
fi

[ "$fail" -eq 0 ] || exit 1
./scripts/diffconfig.sh > "$META_DIR/diffconfig.txt" || true
cp .config "$META_DIR/defconfig.config"
echo "prepare OK: zte_g7615 + zte_g7615v2 + honk-inbound/luci-app-honk/vmlinux-btf-builtin selected, BTF+ccache enabled"
grep -E '^(CONFIG_TARGET_|CONFIG_DEVEL=|CONFIG_CCACHE=|CONFIG_PACKAGE_(honk|luci-app-honk)=|CONFIG_KERNEL_DEBUG_INFO_BTF=)' .config
