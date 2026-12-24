# ZTE G7615 + G7615V2 ZWRT + honk-inbound/doona 云编译

独立 CI 仓库脚手架：把本目录内容放到仓库根目录，手动 Run workflow。
单 job、multi-profile + per-device rootfs 双编，冷缓存预计约 3–3.5 小时。

## 默认输入

- `source_repo=lt8864/ZWRT`，`source_ref=next`
- `honk_repo=6106757-lab/honk-inbound`，`honk_ref=6.6-rc`
- `disable_flow_offload=true`
- daeuniverse/openwrt-packages 包定义固定提交 `cfed668a3f8b93eccc833f00c80bc9b5620f6d98`，只注入 honk / luci-app-honk / luci-lib-daeuniverse / vmlinux-btf-builtin，honk-inbound 源码放 `package/daeuniverse/honk/src`。

## 与预编译版差异

honk 从源码编译（defaults + `ebpf,native-ui`）：Rust stable（rust-toolchain.toml）+ aarch64-unknown-linux-musl、eBPF nightly（crates/honk-ebpf/rust-toolchain.toml）、bpf-linker 按 honk 仓库 `.github/ci/pins.env` 锁定版本并 SHA256 校验、doona 按 pins 内嵌（不是独立包、不是 /usr/share/doona）。不要设 `HONK_VERSION_OVERRIDE`；版本从 Cargo.toml 读。

## 刷机警告

- **两台固件不能混刷**：G7615（ZX279132，镜像前缀 `zwrt-zte-zx279132-zte_g7615-`）是 Syzygy 双 UBI，需先装 Syzygy U-Boot 并 TFTP initramfs 验证；G7615V2（ZX279133，前缀 `zwrt-zte-zx279133-zte_g7615v2-`）是共享动态 UBI。
- honk 默认禁用，刷完先在 LuCI 配节点再启用。
- flow offload 首启默认关闭（NPU 硬件卸载会绕过 honk TC/eBPF）。
- doona/native API 端口（9527）不要暴露到 WAN。
