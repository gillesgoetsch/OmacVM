#!/bin/bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: macos/build-qemu-gpu-runtime.sh [--archive-dir DIR]

Build the pinned QEMU/VirGL source stack for macOS 15.0 with Try Omarchy's Cocoa identity,
dynamic-display, immersive-mode, pause-ownership, pinch-zoom, and ISO
keyboard patches, then relocate, sign, validate, and
atomically stage it at:
  macos/.build/qemu-gpu-runtime

The build is Apple-Silicon/HVF-only. It enables Cocoa+VirGL, SLIRP user
networking, SDL duplex audio, and virtio-9p folder sharing. All downloaded source archives and wheels are
immutable and checksum-pinned; scratch sources are removed on every exit.

It also builds the UEFI firmware with Omarchy's boot logo (build-edk2.sh);
OMACVM_FIRMWARE=qemu keeps QEMU's prebuilt firmware instead.

Set OMARCHY_RUNTIME_BUILD_JOBS to a positive integer to bound compilation.
Set OMACVM_RUNTIME_KOSMICKRISP=1 to add KosmicKrisp (build-kosmickrisp.sh), which
Venus uses on macOS 26 and newer; without it the runtime has MoltenVK only.
With --archive-dir, reuse already-downloaded pinned archives from DIR. Every
archive is copied into private scratch space and checksum-verified before use.
EOF
}

# Use the guarded array expansions below: Bash 3.2 treats an empty array as
# unbound under nounset, even when it has been initialized.
ninja_jobs=()
if [[ -n ${OMARCHY_RUNTIME_BUILD_JOBS:-} ]]; then
  [[ $OMARCHY_RUNTIME_BUILD_JOBS =~ ^[1-9][0-9]{0,5}$ ]] || {
    echo 'qemu-source-build: OMARCHY_RUNTIME_BUILD_JOBS must be a positive integer' >&2
    exit 64
  }
  ninja_jobs=(-j "$OMARCHY_RUNTIME_BUILD_JOBS")
fi

archive_cache=
while (($#)); do
  case "$1" in
    --archive-dir)
      (($# >= 2)) || { usage >&2; exit 64; }
      [[ -z $archive_cache ]] || { usage >&2; exit 64; }
      archive_cache=$2
      shift 2
      ;;
    --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 64
      ;;
  esac
done

native_dir=$(cd "$(dirname "$0")" && pwd -P)

# KosmicKrisp (Venus on macOS 26+, from a pinned Mesa commit) is opt-in:
# OMACVM_RUNTIME_KOSMICKRISP=1. Its build needs Homebrew LLVM and SPIR-V tools,
# so check the build machine before the long QEMU build. Without it the
# runtime has MoltenVK only.
# OMACVM_KOSMICKRISP_FROM=DIR: one built on another Mac (import-kosmickrisp.sh).
case ${OMACVM_RUNTIME_KOSMICKRISP:-0} in
  0) with_kosmickrisp=0 ;;
  1) if [[ -n ${OMACVM_KOSMICKRISP_FROM:-} ]]; then
       "$native_dir/import-kosmickrisp.sh" "$OMACVM_KOSMICKRISP_FROM" --stamp >/dev/null
     else
       "$native_dir/build-kosmickrisp.sh" --check
     fi
     with_kosmickrisp=1 ;;
  *) echo 'qemu-source-build: OMACVM_RUNTIME_KOSMICKRISP must be 0 or 1' >&2; exit 64 ;;
esac
texture_patch="$native_dir/patches/qemu-texture-borrowing-11.1.patch"
gpu_fix_patch="$native_dir/patches/qemu-gpu-spike-resolution-fix.patch"
identity_patch="$native_dir/patches/qemu-cocoa-product-identity.patch"
display_patch="$native_dir/patches/qemu-cocoa-dynamic-display.patch"
immersive_patch="$native_dir/patches/qemu-cocoa-immersive-mode.patch"
full_grab_patch="$native_dir/patches/qemu-cocoa-full-grab-focus.patch"
reenable_patch="$native_dir/patches/qemu-cocoa-full-grab-reenable.patch"
pause_ownership_patch="$native_dir/patches/qemu-cocoa-pause-ownership.patch"
pinch_patch="$native_dir/patches/qemu-cocoa-pinch-zoom.patch"
precise_scroll_patch="$native_dir/patches/qemu-cocoa-precise-scroll.patch"
iso_swap_patch="$native_dir/patches/qemu-cocoa-iso-section-grave-swap.patch"
injected_text_patch="$native_dir/patches/qemu-cocoa-injected-text.patch"
audio_device_patch="$native_dir/patches/qemu-sdl-audio-device-selection.patch"
audio_recovery_patch="$native_dir/patches/qemu-hda-full-ring-recovery.patch"
shared_folder_patch="$native_dir/patches/qemu-9p-guest-owner.patch"
memory_reclaim_patch="$native_dir/patches/qemu-hvf-free-page-reclaim.patch"
mapped_sections_patch="$native_dir/patches/qemu-hvf-mapped-sections.patch"
reclaim_reusable_patch="$native_dir/patches/qemu-hvf-free-page-reclaim-reusable.patch"
own_view_sweep_patch="$native_dir/patches/qemu-hvf-own-view-sweep.patch"
strchrnul_patch="$native_dir/patches/qemu-darwin-strchrnul-compat.patch"
usb_exact_bus_patch="$native_dir/patches/qemu-usb-host-exact-bus.patch"
slirp_patch="$native_dir/patches/libslirp-darwin-icmp-matching.patch"
udp_patch="$native_dir/patches/libslirp-ipv4-udp-translation.patch"
fence_poll_patch="$native_dir/patches/qemu-darwin-gpu-fence-poll.patch"
virgl_native_patch="$native_dir/patches/virgl-native-opengl.patch"
virgl_int_tex_patch="$native_dir/patches/virgl-texture-integer-samplers.patch"
virgl_videotoolbox_patch="$native_dir/patches/virgl-videotoolbox-decode.patch"
virgl_row_size_patch="$native_dir/patches/virgl-transfer-row-size.patch"
virgl_vt_encode_patch="$native_dir/patches/virgl-videotoolbox-encode.patch"
hidden_window_patch="$native_dir/patches/qemu-cocoa-hidden-for-tests.patch"
virgl_skip_draws_patch="$native_dir/patches/virgl-shader-failure-skip-draws.patch"
virgl_loss_report_patch="$native_dir/patches/virgl-context-loss-report.patch"
virgl_test_fault_patch="$native_dir/patches/virgl-test-shader-fault.patch"
virgl_null_variant_patch="$native_dir/patches/virgl-shader-variant-null-checks.patch"
virgl_shader_limits_patch="$native_dir/patches/virgl-shader-size-limits.patch"
virgl_venus_lost_patch="$native_dir/patches/virgl-venus-lost-context-fences.patch"
virgl_instance_id_patch="$native_dir/patches/virgl-core-instance-id.patch"
virgl_xfb_end_patch="$native_dir/patches/virgl-transform-feedback-end.patch"
virgl_so_checks_patch="$native_dir/patches/virgl-stream-output-checks.patch"
virgl_gl_error_patch="$native_dir/patches/virgl-gl-error-skip-command.patch"
virgl_buffer_checks_patch="$native_dir/patches/virgl-buffer-binding-checks.patch"
virgl_draw_checks_patch="$native_dir/patches/virgl-draw-range-checks.patch"
virgl_ubo_checks_patch="$native_dir/patches/virgl-uniform-buffer-checks.patch"
virgl_index_clamp_patch="$native_dir/patches/virgl-shader-index-clamp.patch"
virgl_vertex_format_patch="$native_dir/patches/virgl-vertex-format-checks.patch"
virgl_ubo_align_patch="$native_dir/patches/virgl-uniform-buffer-alignment.patch"
virgl_block_array_patch="$native_dir/patches/virgl-uniform-block-array.patch"
virgl_draw_error_patch="$native_dir/patches/virgl-draw-gl-error-check.patch"
virgl_vertex_unused_patch="$native_dir/patches/virgl-vertex-unused-first-input.patch"
virgl_memory_budget_patch="$native_dir/patches/virgl-resource-memory-budget.patch"
virgl_queue_flush_patch="$native_dir/patches/virgl-control-queue-flush.patch"
virgl_venus_robust_patch="$native_dir/patches/virgl-venus-robust-buffer-access.patch"
virgl_shader_core_glsl_version_patch="$native_dir/patches/virgl-shader-core-glsl-version.patch"
virgl_shader_shadow_lod_patch="$native_dir/patches/virgl-shader-shadow-lod-extension.patch"
virgl_shader_int_outputs_patch="$native_dir/patches/virgl-shader-integer-outputs.patch"
virgl_blitter_core_glsl_version_patch="$native_dir/patches/virgl-blitter-core-glsl-version.patch"
virgl_blitter_integer_msaa_patch="$native_dir/patches/virgl-blitter-integer-msaa.patch"
virgl_framebuffer_no_attachments_patch="$native_dir/patches/virgl-framebuffer-no-attachments.patch"
virgl_caps_sampler_limit_patch="$native_dir/patches/virgl-caps-sampler-limit.patch"
virgl_budget_loss_patch="$native_dir/patches/virgl-resource-budget-context-loss.patch"
virgl_venus_budget_patch="$native_dir/patches/virgl-venus-memory-budget.patch"
prepare_runtime="$native_dir/prepare-qemu-gpu-runtime.sh"
pinned_bottles="$native_dir/pinned-runtime-bottles.sh"

qemu_commit=c3d48b7d1e89604920e5b81b91140c2ad39a1943
qemu_root="qemu-$qemu_commit"
qemu_archive_name="$qemu_root.tar.gz"
qemu_url="https://gitlab.com/qemu-project/qemu/-/archive/$qemu_commit/$qemu_archive_name"
qemu_sha256=7563781d7dec46f11509801e027f852597235d29ca7afa44a07ed9d8b108b8cd

texture_patch_sha256=b20bdf9a7d7ccda5b86366ad9d09a3bf95308b98a06b1ece281344405bcc7ab9
gpu_fix_patch_sha256=b554e1ef9910d0891d69ee0fe84e479559c057dc28291e36e1524031808fc69f
identity_patch_sha256=5c9358c2858a74d6a678eacaae550a021f3e616c98c4e4e98c0e50bd869a0666
display_patch_sha256=1ce59350b6b8e6842bc0c9ca34c97f54cb75e85e2d7b35e5b483858654c4d693
immersive_patch_sha256=2462463932f7db0d659f754f7f9c182884564dbcd7d4b8e523f1b57f0bd9fe5b
full_grab_patch_sha256=d94aaa7b8b8b97eb25a5ace2b3a1268985e1b16e4e6201847b926b8ee709dbfb
reenable_patch_sha256=f6ed7e01e1554049aa3cf2964d1f4a851cb1735208f9ddc88eeb608d1b7fbaed
pause_ownership_patch_sha256=1a5729b36eb3e437395d41883a10c3c652df71d289d5df84d95aebd49c78a8f0
pinch_patch_sha256=37acb8895dddd35fc66812d0c49ec5fc697f9127e9e12ed2e60d17999bf32aee
precise_scroll_patch_sha256=54252b3b19358aa7e2c75d5f50775a7f488ef2d8b4db8723ba4768b56316a78f
iso_swap_patch_sha256=57f33a5fb08fb90a7813b13bb7037a13198e4d7db230085b1faa28b284cf2387
injected_text_patch_sha256=18d64d52f715d0cf1b2b6d1761059371e1859ee61faf3cc4800e2effc1ed4dd1
audio_device_patch_sha256=03aca71c26163c337338cc3b2013c35430690fc0e8b66c5ce92a42f59a9b3334
audio_recovery_patch_sha256=d1e93fd303777f424d7b11522fcf44bf726058901e85de3920c33e9083f301ea
shared_folder_patch_sha256=41247692501655393ae3a40f56915472ab29b6e89c5173e33db1f62cca56632f
memory_reclaim_patch_sha256=5d422130996b99145d017d4429df660a07c757388ef7d52cba389766c18b0acf
mapped_sections_patch_sha256=2991378d565faeaf114bb5948bfa9ad05c39b078e4e1f4c2a674c3283800fab0
reclaim_reusable_patch_sha256=4b86c2c3629dda457f0afe48a2e360341e85ccb499a9d5fd8e1abf7f8ea21cc8
own_view_sweep_patch_sha256=2b61505769ed99e6c7ab56d92daf292a504459a210f5685a3922e628c84406b5
fence_poll_patch_sha256=1ac407bdb617dfc52d004d0ebd0d07641d920f7d3a9756223c6426a207fb1499
virgl_native_patch_sha256=692ed73cf88780b4c0e04c56e3cfb21cec761768dea909d755624e07d82fc60c
virgl_int_tex_patch_sha256=5336df08e7096fb0e4b977ebedf36aac29c6c053df7edbdea7ff5e45273f57e4
virgl_videotoolbox_patch_sha256=de2061490594e835cec37a181995d9a0289bc763fee72e7d5fb35d60dcf29392
virgl_row_size_patch_sha256=c1994d82562625ba8211d1443423b23763b8932fbfe610a416ae6f556010da9f
virgl_vt_encode_patch_sha256=7c92879d7b06a4e06af1c47054d38d2f102bd94f8c264d75ba16eece59625fc7
hidden_window_patch_sha256=22d61f49590966a65f44cb5dd74e2e6254e80e6045f1686e5f379c617745d303
virgl_skip_draws_patch_sha256=7611495f5afd94b016c9cd7126a457bfdcb13f60df46b5a754cb3d584a4002f1
virgl_loss_report_patch_sha256=cfef9d4417fabb60cc559f970598fa7f7da069ff747ff652baddb922ca29905a
virgl_test_fault_patch_sha256=4b09b62f5d1ac73ff056a93891ca4041cfe6ee0f93f7b6bbbcee0fb7b3c94728
virgl_null_variant_patch_sha256=305d6fffe723fa32ffe3576c0e33c68b7358e142d88612817a175489aaa16832
virgl_shader_limits_patch_sha256=df6b333dbeb1fe43fd023551fac8ee2d75228f3866b5b1e456621614dc9c01c9
virgl_instance_id_patch_sha256=67de90babfec3f4abf2b1747f6637bd74e4cd5a2c2cdf0b44eaaeb0e33a6f0d6
virgl_so_checks_patch_sha256=bf9c4f1eeeda2542fec37d225717a93299b165b5820b3d1936651fc8aea62d64
virgl_xfb_end_patch_sha256=ebb035a13cf275be1809856ed79b68da12adebe232d88dadc59e8ccb371e2932
virgl_gl_error_patch_sha256=694dade0eebb88a8de81b45c9cfe48ca55eae5a93284fcb13eeb9a082cbfbc00
virgl_buffer_checks_patch_sha256=8ec68618b2688ede52afcd286283c80e84787bf2e4ccfa5899cff77a79835688
virgl_draw_checks_patch_sha256=308521bdb7ba297ce166a587abb10b590a5564739e600d53b71ce0a473e9b1e8
virgl_ubo_checks_patch_sha256=fdb2c662933bfee31c0f9f871cd69126e0261e1bab767e9334407da2da3b72ff
virgl_index_clamp_patch_sha256=cab18c535c5ed46d2d6c8785c7096c280288d9aff9f30b499c48487ad2c3d933
virgl_vertex_format_patch_sha256=dd1ad464871635c753622037d5f188af821028ade1093866f99e969e53a96ad6
virgl_ubo_align_patch_sha256=0087f49d9f64e497580bbb6174b92ef0990c85eea73afbc18ff34be2084a8f80
virgl_block_array_patch_sha256=8b9fb4870fbd4ee629d2802d10672406c7ad43bdf54ae558bd6427e6f5a4011c
virgl_draw_error_patch_sha256=9243046f78aa8eaa1c22591a3afeafe6a51ea092170ac8370d26ffa57e92c363
virgl_vertex_unused_patch_sha256=1c424509f19ebcd23c17a8fdb1984ddaa64e90e682959d5621236444aa1a2cc6
virgl_memory_budget_patch_sha256=3609979e8b4cb1b0ac14474e30d4ff063d63aebbeef83aba9ef6497bad5ae6ae
virgl_queue_flush_patch_sha256=7f468d955d47cfbf9df75578efddfab0f36256b9b092c8e992f6b78faf67991b
virgl_venus_robust_patch_sha256=1f877c60460374d0d0109089e70de8c0bb3f5d670404d1a0b1e76d426db80946
virgl_budget_loss_patch_sha256=32fca5ea3b3c76d147138935678bc5ca7ded2d17a5922993ba9f9a232caef2a4
virgl_venus_budget_patch_sha256=fdfc1667e0e9b267104fff8113e6754979d1f4d94c32776f29daab17147cf842
virgl_venus_lost_patch_sha256=c88ad7984c70a79e90c9685d39879f445f637ad1a99d5496976049d3fa494fdc
virgl_shader_core_glsl_version_patch_sha256=aa6a6c0055d3b5cdca09e26fba7f2b97a635696e60d9c00835e8edab09cb25c7
virgl_shader_shadow_lod_patch_sha256=c56fb4fa4637f5c634bce74be2a750b9ba321a7ed79cc16787dd579a71da1d92
virgl_shader_int_outputs_patch_sha256=79ab17b35d689f58736c853aa7cdc4a2d8b2e91897e9e4cccb8ebf584acc0d57
virgl_blitter_core_glsl_version_patch_sha256=aa73744e14d048435df10343839fc1962d079110a895c7c27ed8f6b67788a11e
virgl_blitter_integer_msaa_patch_sha256=eb113286234b36d976546c443df19d4faee76cd48448e77cc00b4e227277831e
virgl_framebuffer_no_attachments_patch_sha256=21d98c69877901238db0f50cc610e7156decaebf2e41775e11cd8dea539986f5
virgl_caps_sampler_limit_patch_sha256=ec779a77aab1384dd5f2c046e9d3238ee11c840dd19577bb6f96fb7e85ff2169
strchrnul_patch_sha256=ec1048dd0e8ebe53bf7e8a3bca9bf2f5f4336cd607d4cd077437470e9a32094a
usb_exact_bus_patch_sha256=5e39159171295c566d014a1ef2744130f80fa02b742c349fa47373b00ae697ec
udp_patch_sha256=95e8ee890be78cdce70b3ee54a8adac27be02421be08b986ae987c74ef8cec8c
slirp_patch_sha256=20f3d424c79929fb82d240d0ee06b99e9f93ecfb9460579dc414303820d59f90
slirp_source_root=libslirp-v4.9.4
slirp_archive_name="$slirp_source_root.tar.gz"
slirp_url="https://gitlab.freedesktop.org/slirp/libslirp/-/archive/v4.9.4/$slirp_archive_name"
slirp_sha256=3998863b020aeda34bddc567097c6efba55a78cdf6eeee6bcd42c11ef23967da
meson_root=meson-1.9.0
meson_archive_name="$meson_root.tar.gz"
meson_url="https://github.com/mesonbuild/meson/releases/download/1.9.0/$meson_archive_name"
meson_sha256=cd27277649b5ed50d19875031de516e270b22e890d9db65ed9af57d18ebc498d
macos_deployment_target=15.0

keycodemap_commit=f5772a62ec52591ff6870b7e8ef32482371f22c6
keycodemap_root="keycodemapdb-$keycodemap_commit"
keycodemap_archive_name="$keycodemap_root.tar.gz"
keycodemap_url="https://gitlab.com/qemu-project/keycodemapdb/-/archive/$keycodemap_commit/$keycodemap_archive_name"
keycodemap_sha256=d014b53382dbb17b8196ad12f50de7f20d0ef1b9f7d54b0be51a6cbb14209195

dtc_commit=b6910bec11614980a21e46fbccc35934b671bd81
dtc_root="dtc-$dtc_commit"
dtc_archive_name="$dtc_root.tar.gz"
dtc_url="https://git.kernel.org/pub/scm/utils/dtc/dtc.git/snapshot/$dtc_archive_name"
dtc_sha256=e115f987eec23a1ba25150a46ced1675de3716072d3b4905afb3a9cda0f007c7

ninja_version=1.13.0
ninja_archive_name=ninja-1.13.0-py3-none-macosx_10_9_universal2.whl
ninja_url="https://files.pythonhosted.org/packages/3c/74/d02409ed2aa865e051b7edda22ad416a39d81a84980f544f8de717cab133/$ninja_archive_name"
ninja_sha256=fa2a8bfc62e31b08f83127d1613d10821775a0eb334197154c4d6067b7068ff1

virgl_version=1.0.42
setuptools_archive_name=setuptools-84.0.0-py3-none-any.whl
setuptools_url="https://files.pythonhosted.org/packages/95/9c/c510029fc6ef33a6275cd2c5d3cecd6613dfd6aa401d57c54f1c18852ccf/$setuptools_archive_name"
setuptools_sha256=51a52592b3b99e102b609654876bd65f19f999935166d1352678931132b0c670

# wheel 0.48 resolves `packaging` at install time and mkvenv runs offline, so
# the vendored set must carry it; no Mac ships it with the system Python.
packaging_archive_name=packaging-26.3-py3-none-any.whl
packaging_url="https://files.pythonhosted.org/packages/63/34/ba1c580383c9eada3711951fef0795c80b829a078d72188184bcab9dd527/$packaging_archive_name"
packaging_sha256=d7193f7c8e4e93f444fde0262bf90af30e16fa0ad0ad44cb553c87339b23cd1c

wheel_archive_name=wheel-0.48.0-py3-none-any.whl
wheel_url="https://files.pythonhosted.org/packages/2e/29/69cfbb602cd91690c55d38ba9fe53e6a7e76a6fa647bf38f19c138d25449/$wheel_archive_name"
wheel_sha256=3217dcc807155e45db462d7ef2431f5ddda0d7273b700d05a67b271ceb1287ab

pip_archive_name=pip-26.2.1-py3-none-any.whl
pip_url="https://files.pythonhosted.org/packages/f3/6e/1736e5b4ae2b778ef2f81c47d797de9f891d4d8acb047a24ca37a60294dd/$pip_archive_name"
pip_sha256=71138adf1f4ca900cdb7d289c21b7494329f2332b6d85f0e1c42108c0384ed3e

# Build the same renderer and patches as the 1.0.42 bottle, targeting 15.0.
# The published bottle targets Tahoe; lowering only QEMU's target is insufficient.
virgl_source_root=virglrenderer-1.3.0
virgl_archive_name="$virgl_source_root.tar.gz"
# Two sources of the same file, tried in this order; either must have the pinned
# checksum. GitLab packs its archives on request: for a while in December 2026
# this one had the same files but another checksum, and "429 Too Many Requests"
# for some (#907). Buildroot's mirror keeps the file as it was.
virgl_url="https://sources.buildroot.net/virglrenderer/$virgl_archive_name"
virgl_url_2="https://gitlab.freedesktop.org/virgl/virglrenderer/-/archive/1.3.0/$virgl_archive_name"
virgl_sha256=065bc56e89e6f631f96101cd62eba0748e48eb888b434edc86e89d05395e76f3
# The tap's patches and tests at a commit, not its tag: v1.0.42 was moved on
# 2026-10-18 (only its CI file and the formula's checksums changed, the
# patches and tests are the same), and the tag's archive changed with it.
virgl_tap_commit=de31b78a88b2f9eea04dff32438e6283b400edf7
virgl_tap_root=homebrew-virglrenderer-$virgl_tap_commit
virgl_tap_archive_name="$virgl_tap_root.tar.gz"
virgl_tap_url="https://codeload.github.com/startergo/homebrew-virglrenderer/tar.gz/$virgl_tap_commit"
virgl_tap_sha256=373db13456610847b97a2d442f1b7cd2ffa0c9a60c6850dc2185d40b09dfa5e4
# SPIRV-Tools' validator for the guest's SPIR-V (virgl-venus-spirv-validate.patch, #624): the
# release and the SPIRV-Headers commit its DEPS names (MoltenVK 1.4.2 uses the same headers),
# built static with hidden symbols by the pinned CMake.
spirv_tools_root_name=SPIRV-Tools-2026.3
spirv_tools_archive_name="$spirv_tools_root_name.tar.gz"
spirv_tools_url="https://codeload.github.com/KhronosGroup/SPIRV-Tools/tar.gz/refs/tags/v2026.3"
spirv_tools_sha256=fff0667b25dfb98177da3cc4cc61ac277d076786df42baaf8d9635a25bdf9226
spirv_headers_commit=29981f65241605e08b0ede4cfeb999fe3b723c6a
spirv_headers_root_name="SPIRV-Headers-$spirv_headers_commit"
spirv_headers_archive_name="$spirv_headers_root_name.tar.gz"
spirv_headers_url="https://codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/$spirv_headers_commit"
spirv_headers_sha256=232899f1ad4104fb5bc377b94596c7621575eee62ad9a9e8f929b63a7dd8a7ad
cmake_root=cmake-3.31.6-macos-universal
cmake_archive_name="$cmake_root.tar.gz"
cmake_url="https://github.com/Kitware/CMake/releases/download/v3.31.6/$cmake_archive_name"
cmake_sha256=330b9514f5112e5ed4fb08b8b05803b776fd9b539a6ae12927d14dcc0ee2ba8d
pyyaml_root=pyyaml-6.0.3
pyyaml_archive_name="$pyyaml_root.tar.gz"
pyyaml_url="https://files.pythonhosted.org/packages/05/8e/961c0007c59b8dd7729d542c61a4d537767a59645b82a0b521206e1e25c2/$pyyaml_archive_name"
pyyaml_sha256=d76623373421df22fb4cf8817020cbb7ef15c725b9d5e45f17e189bfc384190f

angle_version=1.0.16
angle_archive_name=angle-1.0.16.arm64_sequoia.bottle.tar.gz
angle_url="https://github.com/startergo/homebrew-angle/releases/download/v1.0.16/$angle_archive_name"
angle_sha256=29fe2175b157a65f12879f9a12b5c8f94d0a76fafdf41ff009a2fdb4e9df525c

epoxy_version=1.0.5
epoxy_archive_name=libepoxy-1.0.5.arm64_sequoia.bottle.tar.gz
epoxy_url="https://github.com/startergo/homebrew-libepoxy/releases/download/v1.0.5/$epoxy_archive_name"
epoxy_sha256=109384a1d37edf207a9b9f3d8950710c00767635b3c7ff295e3af83611876ef2

die() {
  echo "qemu-source-build: $*" >&2
  exit 1
}

log() {
  echo "[qemu-source-build] $*"
}

[[ -f $pinned_bottles && ! -L $pinned_bottles ]] || {
  echo "qemu-source-build: missing pinned bottle manifest: $pinned_bottles" >&2
  exit 1
}
# shellcheck source=macos/pinned-runtime-bottles.sh
source "$pinned_bottles"

for tool in awk bash chmod curl ditto file grep install mkdir mktemp patch \
  pkg-config rm sed shasum sw_vers tar uname; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool is unavailable: $tool"
done
# The build's python3 (3.11 or newer, not Apple's shim): build-python.sh. It
# goes first in PATH alone, in a folder of its own, so cc and the rest stay
# as PATH has them (a whole toolchain folder first would shadow /usr/bin/cc,
# and the Command Line Tools' clang does not find the SDK on its own).
# shellcheck source=build-python.sh
source "$native_dir/build-python.sh"

[[ $(uname -s) == Darwin ]] || die "this source build requires macOS"
[[ $(uname -m) == arm64 ]] || die "this source build requires Apple Silicon (arm64)"
macos_major=$(sw_vers -productVersion | awk -F. '{ print $1 }')
[[ $macos_major =~ ^[0-9]+$ ]] || die "could not determine the macOS version"
((macos_major >= 15)) || die "the pinned GPU bottles require macOS 15 or newer"
[[ -f $identity_patch && ! -L $identity_patch ]] || \
  die "missing Cocoa product-identity patch: $identity_patch"
[[ -f $display_patch && ! -L $display_patch ]] || \
  die "missing dynamic-display patch: $display_patch"
[[ -f $immersive_patch && ! -L $immersive_patch ]] || \
  die "missing immersive-mode patch: $immersive_patch"
[[ -f $full_grab_patch && ! -L $full_grab_patch ]] || \
  die "missing Cocoa full-grab patch: $full_grab_patch"
[[ -f $reenable_patch && ! -L $reenable_patch ]] || \
  die "missing Cocoa full-grab re-enable patch: $reenable_patch"
[[ -f $pause_ownership_patch && ! -L $pause_ownership_patch ]] || \
  die "missing Cocoa pause-ownership patch: $pause_ownership_patch"
[[ -f $pinch_patch && ! -L $pinch_patch ]] || \
  die "missing Cocoa pinch-zoom patch: $pinch_patch"
[[ -f $precise_scroll_patch && ! -L $precise_scroll_patch ]] || \
  die "missing Cocoa precise-scroll patch: $precise_scroll_patch"
[[ -f $iso_swap_patch && ! -L $iso_swap_patch ]] || \
  die "missing Cocoa ISO Section/Grave swap patch: $iso_swap_patch"
[[ -f $audio_device_patch && ! -L $audio_device_patch ]] || \
  die "missing SDL audio-device patch: $audio_device_patch"
[[ -f $texture_patch && ! -L $texture_patch ]] || \
  die "missing texture-borrowing patch: $texture_patch"
[[ -f $shared_folder_patch && ! -L $shared_folder_patch ]] || \
  die "missing 9p shared-folder patch: $shared_folder_patch"
[[ -f $memory_reclaim_patch && ! -L $memory_reclaim_patch ]] || \
  die "missing HVF free-page reclaim patch: $memory_reclaim_patch"
[[ -f $mapped_sections_patch && ! -L $mapped_sections_patch ]] || \
  die "missing HVF mapped-sections patch: $mapped_sections_patch"
[[ -f $reclaim_reusable_patch && ! -L $reclaim_reusable_patch ]] || \
  die "missing HVF free-page reclaim (reusable) patch: $reclaim_reusable_patch"
[[ -f $own_view_sweep_patch && ! -L $own_view_sweep_patch ]] || \
  die "missing HVF own-view sweep patch: $own_view_sweep_patch"
[[ -f $strchrnul_patch && ! -L $strchrnul_patch ]] || \
  die "missing Darwin strchrnul compatibility patch: $strchrnul_patch"
[[ -f $usb_exact_bus_patch && ! -L $usb_exact_bus_patch ]] || \
  die "missing USB exact-bus patch: $usb_exact_bus_patch"
[[ -x $prepare_runtime && ! -L $prepare_runtime ]] || \
  die "missing runtime preparation script: $prepare_runtime"
if [[ -n $archive_cache ]]; then
  [[ $archive_cache == /* ]] || die "--archive-dir must be an absolute path"
  [[ -d $archive_cache && ! -L $archive_cache ]] || \
    die "--archive-dir must name a regular directory: $archive_cache"
fi

work_dir=
# QEMU's configure refuses a folder with spaces (a home on "Macintosh SSD",
# say): then the scratch files go to macOS's temp folder.
scratch_root="$native_dir/.build/tmp"
if [[ $scratch_root == *[[:space:]]* ]]; then
  scratch_root=$(cd "${TMPDIR:-/private/tmp}" && pwd -P) || die "no temp folder: ${TMPDIR:-/private/tmp}"
  [[ $scratch_root != *[[:space:]]* ]] || die "build OmacVM from a folder without spaces in its path"
fi
remove_work_dir() {
  local path=$1
  [[ -n $path && ( -e $path || -L $path ) ]] || return 0
  [[ $path == "$scratch_root"/omarchy-qemu-source-build.* ]] || \
    die "refusing to remove unexpected scratch path: $path"
  rm -rf -- "$path"
}

cleanup() {
  local exit_status=$?
  trap - EXIT HUP INT TERM
  # OMACVM_RUNTIME_KEEP_WORK=1 (or OMACVM_RUNTIME_KEEP_SCRATCH=1) keeps the
  # sources and build trees (for rebuilding one library by hand while working
  # on a patch: ninja in place).
  if [[ -n $work_dir && ( ${OMACVM_RUNTIME_KEEP_WORK:-} == 1 || -n ${OMACVM_RUNTIME_KEEP_SCRATCH:-} ) ]]; then
    echo "[qemu-source-build] kept work dir: $work_dir" >&2
  else
    [[ -z $work_dir ]] || remove_work_dir "$work_dir" || true
  fi
  exit "$exit_status"
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$scratch_root"
work_dir=$(mktemp -d "$scratch_root/omarchy-qemu-source-build.XXXXXX")
archive_dir="$work_dir/archives"
listing_dir="$work_dir/listings"
source_parent="$work_dir/source"
dependency_root="$work_dir/dependencies"
tool_root="$work_dir/tools"
mkdir -p "$archive_dir" "$listing_dir" "$source_parent" "$dependency_root" "$tool_root"
build_python=$(omacvm_build_python "$work_dir/python-bin") || exit 1
PATH="$work_dir/python-bin:$PATH"
log "python3 for the build: $build_python ($(python3 --version 2>&1))"

# LABEL SHA OUTPUT URL [URL...]: the first source whose file has the pinned
# checksum. One that fails or gives another file is named, then the next.
download_and_verify() {
  local label=$1
  local expected_sha=$2
  local output=$3
  local url actual_sha problem=
  shift 3

  log "Downloading $label"
  for url in "$@"; do
    [[ -z $problem ]] || log "$problem; trying $url"
    rm -f -- "$output"
    if ! curl --fail --location --silent --show-error \
      --proto '=https' --tlsv1.2 --retry 3 --retry-all-errors --connect-timeout 20 \
      --output "$output" "$url"; then
      problem="$label download failed: $url"
      continue
    fi
    actual_sha=$(shasum -a 256 "$output" | awk '{ print $1 }')
    [[ $actual_sha != "$expected_sha" ]] || return 0
    problem="$label checksum mismatch: expected $expected_sha, got $actual_sha from $url"
  done
  rm -f -- "$output"
  die "$problem"
}

# LABEL URL SHA OUTPUT [URL...]: from the archive cache, else from URL, else
# from the other sources of the same file.
obtain_and_verify() {
  local label=$1
  local url=$2
  local expected_sha=$3
  local output=$4
  local cached
  local actual_sha
  shift 4

  if [[ -z $archive_cache ]]; then
    download_and_verify "$label" "$expected_sha" "$output" "$url" "$@"
    return
  fi

  cached="$archive_cache/${output##*/}"
  [[ -f $cached && ! -L $cached ]] || \
    die "archive cache is missing a regular ${output##*/}"
  actual_sha=$(shasum -a 256 "$cached" | awk '{ print $1 }')
  [[ $actual_sha == "$expected_sha" ]] || \
    die "$label cache checksum mismatch: expected $expected_sha, got $actual_sha"
  log "Using cached $label"
  install -m 0644 "$cached" "$output"
}

verify_file_sha() {
  local label=$1
  local path=$2
  local expected=$3
  local actual

  actual=$(shasum -a 256 "$path" | awk '{ print $1 }') || \
    die "could not hash $label"
  [[ $actual == "$expected" ]] || \
    die "$label checksum mismatch: expected $expected, got $actual"
}

# Every patch file is pinned in patches/SHA256SUMS: a changed patch, or one
# that is not listed, stops the build. After changing a patch on purpose:
#   (cd patches && shasum -a 256 *.patch > SHA256SUMS)
verify_patch_manifest() {
  local manifest="$native_dir/patches/SHA256SUMS" expected name path
  local listed=" "
  [[ -f $manifest ]] || die "patches/SHA256SUMS is missing"
  while read -r expected name; do
    [[ -n $name ]] || continue
    verify_file_sha "patch $name" "$native_dir/patches/$name" "$expected"
    listed+="$name "
  done < "$manifest"
  for path in "$native_dir"/patches/*.patch; do
    name=$(basename "$path")
    [[ $listed == *" $name "* ]] || die "patch not pinned in patches/SHA256SUMS: $name"
  done
}

validate_tar_root() {
  local label=$1
  local archive=$2
  local expected_root=$3
  local listing=$4
  local member

  tar -tzf "$archive" >"$listing" || die "$label is not a readable gzip tar archive"
  [[ -s $listing ]] || die "$label archive is empty"
  while IFS= read -r member; do
    member=${member#./}
    case "$member" in
      ""|/*|..|../*|*/..|*/../*) die "$label contains an unsafe path: $member" ;;
    esac
    case "$member" in
      "$expected_root"|"$expected_root/"|"$expected_root/"*) ;;
      *) die "$label contains a path outside $expected_root: $member" ;;
    esac
  done <"$listing"
}

slirp_archive="$archive_dir/$slirp_archive_name"
meson_archive="$archive_dir/$meson_archive_name"
qemu_archive="$archive_dir/$qemu_archive_name"
keycodemap_archive="$archive_dir/$keycodemap_archive_name"
dtc_archive="$archive_dir/$dtc_archive_name"
ninja_archive="$archive_dir/$ninja_archive_name"
virgl_archive="$archive_dir/$virgl_archive_name"
spirv_tools_archive="$archive_dir/$spirv_tools_archive_name"
spirv_headers_archive="$archive_dir/$spirv_headers_archive_name"
cmake_archive="$archive_dir/$cmake_archive_name"
virgl_tap_archive="$archive_dir/$virgl_tap_archive_name"
pyyaml_archive="$archive_dir/$pyyaml_archive_name"
angle_archive="$archive_dir/$angle_archive_name"
epoxy_archive="$archive_dir/$epoxy_archive_name"
setuptools_archive="$archive_dir/$setuptools_archive_name"
wheel_archive="$archive_dir/$wheel_archive_name"
packaging_archive="$archive_dir/$packaging_archive_name"
pip_archive="$archive_dir/$pip_archive_name"

obtain_and_verify "libslirp source" "$slirp_url" "$slirp_sha256" "$slirp_archive"
obtain_and_verify "Meson" "$meson_url" "$meson_sha256" "$meson_archive"
obtain_and_verify "QEMU $qemu_commit" "$qemu_url" "$qemu_sha256" "$qemu_archive"
obtain_and_verify "keycodemapdb $keycodemap_commit" "$keycodemap_url" "$keycodemap_sha256" "$keycodemap_archive"
obtain_and_verify "dtc $dtc_commit" "$dtc_url" "$dtc_sha256" "$dtc_archive"
obtain_and_verify "Ninja $ninja_version" "$ninja_url" "$ninja_sha256" "$ninja_archive"
obtain_and_verify "virglrenderer source" "$virgl_url" "$virgl_sha256" "$virgl_archive" "$virgl_url_2"
obtain_and_verify "virglrenderer patches and regression tests" "$virgl_tap_url" "$virgl_tap_sha256" "$virgl_tap_archive"
obtain_and_verify "SPIRV-Tools source" "$spirv_tools_url" "$spirv_tools_sha256" "$spirv_tools_archive"
obtain_and_verify "SPIRV-Headers $spirv_headers_commit" "$spirv_headers_url" "$spirv_headers_sha256" "$spirv_headers_archive"
obtain_and_verify "CMake" "$cmake_url" "$cmake_sha256" "$cmake_archive"
obtain_and_verify "PyYAML source" "$pyyaml_url" "$pyyaml_sha256" "$pyyaml_archive"
obtain_and_verify "ANGLE $angle_version" "$angle_url" "$angle_sha256" "$angle_archive"
obtain_and_verify "libepoxy $epoxy_version" "$epoxy_url" "$epoxy_sha256" "$epoxy_archive"
while IFS=$'\t' read -r formula version archive_name archive_root archive_sha; do
  pinned_bottle_obtain \
    "$formula" "$formula $version" "$archive_sha" \
    "$archive_dir/$archive_name" "$archive_cache"
  pinned_bottle_validate_archive \
    "$formula $version" "$archive_dir/$archive_name" "$archive_root"
done < <(pinned_core_bottle_manifest)

obtain_and_verify "setuptools" "$setuptools_url" "$setuptools_sha256" "$setuptools_archive"
obtain_and_verify "wheel" "$wheel_url" "$wheel_sha256" "$wheel_archive"
obtain_and_verify "packaging" "$packaging_url" "$packaging_sha256" "$packaging_archive"
obtain_and_verify "pip" "$pip_url" "$pip_sha256" "$pip_archive"

validate_tar_root "QEMU $qemu_commit" "$qemu_archive" "$qemu_root" "$listing_dir/qemu.txt"
validate_tar_root "keycodemapdb" "$keycodemap_archive" "$keycodemap_root" "$listing_dir/keycodemapdb.txt"
validate_tar_root "dtc" "$dtc_archive" "$dtc_root" "$listing_dir/dtc.txt"
validate_tar_root "virglrenderer" "$virgl_archive" "$virgl_source_root" "$listing_dir/virglrenderer.txt"
validate_tar_root "virglrenderer patches" "$virgl_tap_archive" "$virgl_tap_root" "$listing_dir/virgl-tap.txt"
validate_tar_root "SPIRV-Tools" "$spirv_tools_archive" "$spirv_tools_root_name" "$listing_dir/spirv-tools.txt"
validate_tar_root "SPIRV-Headers" "$spirv_headers_archive" "$spirv_headers_root_name" "$listing_dir/spirv-headers.txt"
validate_tar_root "CMake" "$cmake_archive" "$cmake_root" "$listing_dir/cmake.txt"
validate_tar_root "PyYAML" "$pyyaml_archive" "$pyyaml_root" "$listing_dir/pyyaml.txt"
validate_tar_root "ANGLE" "$angle_archive" "angle/$angle_version" "$listing_dir/angle.txt"
validate_tar_root "libepoxy" "$epoxy_archive" "libepoxy/$epoxy_version" "$listing_dir/libepoxy.txt"

validate_tar_root "libslirp source" "$slirp_archive" "$slirp_source_root" "$listing_dir/slirp.txt"
validate_tar_root "Meson" "$meson_archive" "$meson_root" "$listing_dir/meson.txt"
tar -xzf "$slirp_archive" -C "$source_parent"
tar -xzf "$meson_archive" -C "$tool_root"
verify_patch_manifest
verify_file_sha "Darwin ICMP reply matching patch" "$slirp_patch" "$slirp_patch_sha256"
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$slirp_patch"
verify_file_sha "IPv4 UDP reply translation patch" "$udp_patch" "$udp_patch_sha256"
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$udp_patch"
# OmacVM: the guest reaches the Mac's 127.0.0.1 only on the ports it may use.
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$native_dir/patches/omacvm-libslirp-host-ports.patch"
# Non-blocking UDP/ICMP sockets: a send the Mac cannot take at once is dropped
# instead of freezing the VM (Tests/net/test-slirp-udp-stall.sh).
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$native_dir/patches/libslirp-nonblocking-datagram-sockets.patch"
# Host forwards listen with SOMAXCONN: with 1, macOS resets one of two
# connections that come at once (Tests/net/test-slirp-hostfwd-burst.sh).
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$native_dir/patches/libslirp-hostfwd-listen-backlog.patch"
# Closes go off the main loop: with a content filter on the Mac (Little Snitch),
# close() waits up to 1 s and froze the VM (Tests/net/test-slirp-close-stall.sh).
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$native_dir/patches/libslirp-deferred-close.patch"
# The guest leaves QEMU its last descriptors: closes that wait for a queue keep
# theirs, and without any the host forwards (SSH) and the main loop fail (same
# test).
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$native_dir/patches/libslirp-socket-reserve.patch"
tar -xzf "$qemu_archive" -C "$source_parent"
tar -xzf "$virgl_archive" -C "$source_parent"
tar -xzf "$virgl_tap_archive" -C "$source_parent"
tar -xzf "$spirv_tools_archive" -C "$source_parent"
tar -xzf "$spirv_headers_archive" -C "$source_parent"
# only CMake's command and its modules (not cmake-gui and its Qt)
tar -xzf "$cmake_archive" -C "$tool_root" "$cmake_root/CMake.app/Contents/bin/cmake" \
  "$cmake_root/CMake.app/Contents/share"
tar -xzf "$pyyaml_archive" -C "$tool_root"
# Use the pinned pure-Python YAML implementation for generated Gallium tables.
export PYTHONPATH="$tool_root/$pyyaml_root/lib"
export PYTHONNOUSERSITE=1
tar -xzf "$angle_archive" -C "$dependency_root"
tar -xzf "$epoxy_archive" -C "$dependency_root"
while IFS=$'\t' read -r formula version archive_name archive_root archive_sha; do
  tar -xzf "$archive_dir/$archive_name" -C "$dependency_root"
done < <(pinned_core_bottle_manifest)

source_dir="$source_parent/$qemu_root"
[[ -f $source_dir/configure && -f $source_dir/ui/cocoa.m ]] || \
  die "QEMU source archive is incomplete"

install -m 0644 "$setuptools_archive" "$wheel_archive" "$pip_archive" \
  "$packaging_archive" "$source_dir/python/wheels/"

mkdir -p "$source_dir/subprojects/keycodemapdb" "$source_dir/subprojects/dtc"
tar -xzf "$keycodemap_archive" -C "$source_dir/subprojects/keycodemapdb" --strip-components=1
tar -xzf "$dtc_archive" -C "$source_dir/subprojects/dtc" --strip-components=1

verify_file_sha "Try Omarchy texture-borrowing patch" "$texture_patch" "$texture_patch_sha256"
verify_file_sha "Try Omarchy GPU-resolution patch" "$gpu_fix_patch" "$gpu_fix_patch_sha256"
verify_file_sha "Try Omarchy Cocoa product-identity patch" \
  "$identity_patch" "$identity_patch_sha256"
verify_file_sha "Try Omarchy dynamic-display patch" "$display_patch" "$display_patch_sha256"
verify_file_sha "Try Omarchy Cocoa immersive-mode patch" \
  "$immersive_patch" "$immersive_patch_sha256"
verify_file_sha "Try Omarchy Cocoa full-grab patch" \
  "$full_grab_patch" "$full_grab_patch_sha256"
verify_file_sha "Try Omarchy Cocoa full-grab re-enable patch" \
  "$reenable_patch" "$reenable_patch_sha256"
verify_file_sha "Try Omarchy Cocoa pause-ownership patch" \
  "$pause_ownership_patch" "$pause_ownership_patch_sha256"
verify_file_sha "Try Omarchy Cocoa pinch-zoom patch" \
  "$pinch_patch" "$pinch_patch_sha256"
verify_file_sha "Try Omarchy Cocoa precise-scroll patch" \
  "$precise_scroll_patch" "$precise_scroll_patch_sha256"
verify_file_sha "Try Omarchy Cocoa ISO Section/Grave swap patch" \
  "$iso_swap_patch" "$iso_swap_patch_sha256"
verify_file_sha "Try Omarchy Cocoa injected-text patch" \
  "$injected_text_patch" "$injected_text_patch_sha256"
verify_file_sha "Try Omarchy SDL audio-device patch" \
  "$audio_device_patch" "$audio_device_patch_sha256"
verify_file_sha "Try Omarchy 9p shared-folder patch" \
  "$shared_folder_patch" "$shared_folder_patch_sha256"
verify_file_sha "Try Omarchy HVF free-page reclaim patch" \
  "$memory_reclaim_patch" "$memory_reclaim_patch_sha256"
verify_file_sha "Try Omarchy HVF mapped-sections patch" \
  "$mapped_sections_patch" "$mapped_sections_patch_sha256"
verify_file_sha "OmacVM HVF free-page reclaim (reusable) patch" \
  "$reclaim_reusable_patch" "$reclaim_reusable_patch_sha256"
verify_file_sha "OmacVM HVF own-view sweep patch" \
  "$own_view_sweep_patch" "$own_view_sweep_patch_sha256"
verify_file_sha "Try Omarchy Darwin GPU fence polling patch" \
  "$fence_poll_patch" "$fence_poll_patch_sha256"
verify_file_sha "Try Omarchy Darwin strchrnul compatibility patch" \
  "$strchrnul_patch" "$strchrnul_patch_sha256"
verify_file_sha "Try Omarchy USB exact-bus patch" \
  "$usb_exact_bus_patch" "$usb_exact_bus_patch_sha256"

log "Applying the exact render, identity, display, immersive, pause-ownership, audio, folder, Darwin compatibility, memory reclaim, pinch, precise-scroll, ISO keyboard, and USB exact-bus patches"
patch -d "$source_dir" -p1 -f -i "$texture_patch"
patch -d "$source_dir" -p1 -f -i "$gpu_fix_patch"
patch -d "$source_dir" -p1 -f -i "$identity_patch"
patch -d "$source_dir" -p1 -f -i "$display_patch"
patch -d "$source_dir" -p1 -f -i "$immersive_patch"
patch -d "$source_dir" -p1 -f -i "$full_grab_patch"
patch -d "$source_dir" -p1 -f -i "$reenable_patch"
patch -d "$source_dir" -p1 -f -i "$pause_ownership_patch"
verify_file_sha "Try Omarchy HDA full-ring recovery patch" \
  "$audio_recovery_patch" "$audio_recovery_patch_sha256"
patch -d "$source_dir" -p1 -f -i "$audio_device_patch"
patch -d "$source_dir" -p1 -f -i "$audio_recovery_patch"
# OmacVM: no catch-up after a stalled main loop (the guest's sound clock pauses;
# QEMU's ring covers the stall instead of the guest under-running).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-hda-no-catch-up.patch"
patch -d "$source_dir" -p1 -f -i "$shared_folder_patch"
patch -d "$source_dir" -p1 -f -i "$strchrnul_patch"
patch -d "$source_dir" -p1 -f -i "$memory_reclaim_patch"
patch -d "$source_dir" -p1 -f -i "$mapped_sections_patch"
# OmacVM: a free page report gives the old pages back to macOS (the old range
# moved aside under the main lock, advised MADV_FREE_REUSABLE and unmapped on a
# worker thread); counters in qemu.log. The test runs the patched helper,
# queue and worker on guest RAM shared like QEMU's (a real hv_vm_map where
# this Mac allows one), the worker's queue overflowing included.
patch -d "$source_dir" -p1 -f -i "$reclaim_reusable_patch"
"$native_dir/Tests/memory/test-reclaim.sh" "$source_dir" "$work_dir/memory-tests"
# OmacVM: Activity Monitor counts guest RAM once: QEMU remaps its own view of
# the VM's main RAM over itself every few minutes (its page table entries,
# and with them the second count, go; no page is touched); free page reports
# go by the same rule for QEMU's private RAM. The test runs the patched sweep
# and reclaim on guest RAM shared like QEMU's (a real hv_vm_map where this
# Mac allows one) while a thread reads and writes a file into it.
patch -d "$source_dir" -p1 -f -i "$own_view_sweep_patch"
"$native_dir/Tests/memory/test-dcount.sh" "$source_dir" "$work_dir/dcount-tests"
patch -d "$source_dir" -p1 -f -i "$fence_poll_patch"
patch -d "$source_dir" -p1 -f -i "$pinch_patch"
patch -d "$source_dir" -p1 -f -i "$precise_scroll_patch"
patch -d "$source_dir" -p1 -f -i "$iso_swap_patch"
patch -d "$source_dir" -p1 -f -i "$injected_text_patch"
patch -d "$source_dir" -p1 -f -i "$usb_exact_bus_patch"
# OmacVM: usb-host leaves a device the Mac uses alone (no reset: on macOS that
# re-enumerates it); the app's USB devices (docs/usb.md).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-usb-host-busy-device.patch"
# OmacVM: a main loop stall > 2 s is logged with its place.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-main-loop-stall-watchdog.patch"
# OmacVM: app name and icon from the launcher; Quit shuts the guest down;
# a borderless full screen (tests only: see omacvm-cocoa-fullscreen-own-space);
# the window keeps its size; full screen at the
# window's real size; modifiers only from input events; the recording device
# opens off the BQL.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-identity.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-quit-powerdown.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-notch.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-window-size.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullscreen-size.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-modifiers-input-only.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-sdl-audio-capture-thread.patch"
# OmacVM: the playback device opens and closes off the BQL too: a Mac audio
# device that does not answer no longer hangs the VM, it runs without sound.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-sdl-audio-playback-thread.patch"
# OmacVM: playback buffers the Mac's output takes (#548): AirPods refused the
# own thread's 256-frame queue (AudioQueueStart -66681); a refused start tries
# 512, the main loop path's size, at once.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-sdl-audio-out-size-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-sdl-audio-out-size.patch"
"$native_dir/Tests/audio/test-out-size.sh" "$source_dir/audio/sdlaudio.c"
# OmacVM: the main loop (sound card timers, virgl) at user-interactive QoS, so a
# busy guest on a busy Mac no longer delays it and the sound stays clean.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-darwin-main-loop-qos.patch"
# OmacVM: a guest disk flush is a write barrier on the Mac's drive
# (F_BARRIERFSYNC; OMACVM_DISK_FLUSH=full|fsync), so a power cut cannot leave
# the guest's file system half written.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-darwin-disk-flush-barrier.patch"
"$native_dir/Tests/disk/test-flush.sh" "$source_dir" "$work_dir/disk-tests"
# OmacVM: display surfaces in plain memory, not a temp file each
# (OMACVM_SURFACE_MEMORY=file): no file made or deleted with the BQL held.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-darwin-surface-memory.patch"
grep -q 'MAP_PRIVATE | MAP_ANON' "$source_dir/ui/qemu-pixman.c" ||
  die "qemu-darwin-surface-memory.patch: ui/qemu-pixman.c has no anonymous surface memory"
"$native_dir/Tests/display/test-surface-memory.sh" "$source_dir" "$work_dir/surface-tests"
# OmacVM: a window per Mac display in full screen (Virtual-2, Virtual-3, ...).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-displays.patch"
# OmacVM tests: OMACVM_COCOA_HIDDEN=1 (no window), OMACVM_BACKGROUND=1 (window
# behind, never the focus); after the display patch, which has its own test mode.
verify_file_sha "Cocoa hidden-window patch" "$hidden_window_patch" "$hidden_window_patch_sha256"
patch -d "$source_dir" -p1 -f -i "$hidden_window_patch"
# OmacVM: outputs switched on or off together reach the guest (virtio-gpu).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-virtio-gpu-display-event-race.patch"
# OmacVM: big buffers in fragmented guest memory attach (virtio-gpu).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-virtio-gpu-mapping-entries.patch"
# OmacVM: no Dock, menu bar or hot corner from inside full screen (all displays);
# the pointer guard's maths in its own header, unit tested here.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-guard.patch"
"$native_dir/Tests/display/test-pointer-guard.sh"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullscreen-edges.patch"
# Test hook: real full screen on some displays only (OMACVM_TEST_ONLY_DISPLAYS).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-test-only-displays.patch"
# OmacVM: full screen keeps its size over guest reboots (the display, not the view).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullscreen-area.patch"
# OmacVM: QEMU's view context is flushed after surface texture work; guest mode
# changes left whole screen textures in GPU memory. Tested on Apple's software
# renderer with the patched with_gl_view_ctx(), no VM needed.
cocoa_view_flush_patch="$native_dir/patches/qemu-cocoa-gl-view-flush.patch"
cocoa_view_flush_patch_sha256=cf979033b462b39ed264c4899d2711f63674ae61ad091a3933832439fd3c285c
verify_file_sha "QEMU Cocoa view-context flush" \
  "$cocoa_view_flush_patch" "$cocoa_view_flush_patch_sha256"
patch -d "$source_dir" -p1 -f -i "$cocoa_view_flush_patch"
display_tests="$work_dir/display-tests"
mkdir -p "$display_tests"
awk '/^static void with_gl_view_ctx\(CodeBlock block\)$/,/^}$/' "$source_dir/ui/cocoa.m" \
  > "$display_tests/with-gl-view-ctx.inc"
grep -q 'glFlush();' "$display_tests/with-gl-view-ctx.inc" || \
  die "with_gl_view_ctx() in ui/cocoa.m has no glFlush (view-context flush patch)"
cc -fblocks -Wall -Werror -Wno-deprecated-declarations -I"$display_tests" \
  "$native_dir/Tests/display/test-gl-view-flush.c" -framework OpenGL \
  -o "$display_tests/test-gl-view-flush"
"$display_tests/test-gl-view-flush"
# OmacVM: 2D resources (the guest's dumb buffers: console, plymouth, dumb
# screens and cursors) are made with the SCANOUT bind, so the guest memory
# budget's display reserve covers them (test-resource-budget checks the reserve
# with this bind).
virgl_2d_scanout_patch="$native_dir/patches/qemu-virgl-2d-resource-scanout.patch"
virgl_2d_scanout_patch_sha256=24bbe264116db2cea635ba3c1218ec5bcd3a2a1db1cc5cb508f2918528aaec0a
verify_file_sha "QEMU virgl 2D resources as screens" \
  "$virgl_2d_scanout_patch" "$virgl_2d_scanout_patch_sha256"
patch -d "$source_dir" -p1 -f -i "$virgl_2d_scanout_patch"
grep -q 'args.bind = (1 << 1) | (1 << 18);' "$source_dir/hw/display/virtio-gpu-virgl.c" || \
  die "virgl_cmd_create_resource_2d does not make 2D resources as screens"
# OmacVM GPU (docs/architecture/graphics.md): fences reported by virglrenderer's
# sync thread (no 1 ms polling); blobs on 16 KiB host pages, so Venus memory
# maps into the guest; frames shown when the guest flushes, as IOSurfaces.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-async-fence.patch"
# A Venus (ring) fence answers only its own context's commands, never the
# global OpenGL fences (screen recordings came back empty or broken).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-virtio-gpu-async-fence-rings.patch"
"$native_dir/Tests/virgl/test-async-fence-rings.sh" "$source_dir/hw/display/virtio-gpu-virgl.c" || \
  die "hw/display/virtio-gpu-virgl.c: a ring fence still answers global fences (test-async-fence-rings.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-virtio-gpu-blob-alignment.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-on-flush.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-iosurface.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-hvf-virgl-blob-subregion.patch"
# OmacVM: a small high PCI window right above RAM (highmem-mmio-size from
# 1 GiB), so M1/M2 (36-bit VM address space) get a Venus window of 1 GB and more.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-virt-small-high-window.patch"
grep -q 'highmem-mmio-size cannot be smaller than 1 GiB' "$source_dir/hw/arm/virt.c" || \
  die "hw/arm/virt.c does not take a small highmem-mmio-size"
# Frames on the display's refresh: one per refresh, no judder.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-vsync.patch"
# Colour-space tagged frames; 10-bit scanouts in half float; HDR (PQ) with EDR.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-color.patch"
# macOS's own shortcuts go to the VM while it has the keyboard (and its logic's test).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-shortcuts-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-system-shortcuts.patch"
"$native_dir/Tests/keys/test-shortcuts.sh"
# Keys OmacVM's helpers post for macOS (the escape combo's Space shortcut) skip the guest.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-keys-for-macos.patch"
grep -q 'if (omacvm_key_for_macos(event))' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not pass OmacVM's marked keys to macOS (keys-for-macos patch)"
# The escape combo passes QEMU's full-grab tap, so OmacVM Gestures gets it in any tap order.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-escape-combo-tap.patch"
grep -q 'flags & kCGEventFlagMaskCommand, flags & kCGEventFlagMaskShift)) {' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m's event tap does not let the escape combo through (escape-combo-tap patch)"
# The VM's window takes the pointer without a click; the Mac's cursor hides only
# once the guest draws its own (and the logic's test).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-start-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-start.patch"
"$native_dir/Tests/display/test-pointer-start.sh"
grep -q 'omacvmTakePointer:event why:"motion over the VM"' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not take the pointer on motion (pointer-start patch)"
# Idle power: the refresh tick slows to 500 ms while it has nothing to do.
# Its rate logic, taken from the patched ui/cocoa.m, is tested on its own.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-idle-refresh.patch"
awk '/^#define COCOA_REFRESH_SLOW_MS/{f=1} f{print}
     f&&/^static void cocoa_refresh_tick\(bool pending\)$/{t=1} t&&/^}$/{exit}' \
  "$source_dir/ui/cocoa.m" > "$display_tests/idle-refresh.inc"
grep -q '^static void cocoa_refresh_tick(bool pending)$' "$display_tests/idle-refresh.inc" || \
  die "ui/cocoa.m has no cocoa_refresh_tick() (idle refresh patch)"
cc -Wall -Werror -I"$display_tests" "$native_dir/Tests/display/test-idle-refresh.c" \
  -o "$display_tests/test-idle-refresh"
"$display_tests/test-idle-refresh"
OMACVM_IDLE_REFRESH=0 "$display_tests/test-idle-refresh" off
# OmacVM: VM memory and graphics memory in the app menu (read when it opens).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-graphics-memory.patch"
"$native_dir/Tests/display/test-gpu-memory-menu.sh"
# OmacVM: "Features…" in the app menu: the launcher opens the control centre
# in the VM (ControlCentreRoute.swift, src/control/guest/open.sh).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-features-menu.patch"
grep -q '^    omacvm_add_features_item(menu);$' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m has no Features... item in the app menu (features-menu patch)"
# OmacVM: "Restart the Desktop…" in the app menu after Later on the app's
# "desktop stopped drawing" window (shown in the memory menu's update).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-restart-desktop.patch"
"$native_dir/Tests/display/test-restart-desktop.sh"
grep -q '^    omacvm_restart_desktop_update();$' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not update Restart the Desktop when the menu opens (restart-desktop patch)"
# OmacVM: the start animation (OMACVM becomes Omarchy's logo), then Omarchy's
# logo until the guest's desktop, and instead of "Display output is not
# active."; the cells must be the firmware's logo, the animation's table the
# generator's, and its core must keep its timeline and tell the desktop apart.
# After the GPU present patches: it draws the still logo in their IOSurfaces too.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-boot-splash.patch"
python3 "$native_dir/Tests/display/test-boot-splash-cells.py" "$source_dir/ui/omacvm-splash.h" || \
  die "the boot splash's logo is not the firmware's (test-boot-splash-cells.py)"
python3 "$native_dir/boot-logo/make-splash-morph.py" --check "$source_dir/ui/omacvm-splash.h" || \
  die "the start animation's table is not make-splash-morph.py's"
cc -Wall -Wextra -Werror -I"$source_dir/ui" "$native_dir/Tests/display/test-boot-splash-morph.c" \
  -o "$display_tests/test-boot-splash-morph"
"$display_tests/test-boot-splash-morph"
# The logo layer's fade into the desktop runs once ("opacity" in its no-action list).
awk '/NSDictionary \*none = @\{/ { on = 1 } on { print } on && /\};$/ { exit }' "$source_dir/ui/cocoa.m" |
  sed -e 's/.*NSDictionary \*none = //' -e 's/};$/}/' > "$display_tests/intro-actions.inc"
cc -fobjc-arc -Wall -Wextra -Werror -Wno-deprecated-declarations -I"$display_tests" \
  "$native_dir/Tests/display/test-boot-splash-fade.m" -framework Foundation -framework QuartzCore \
  -framework OpenGL -o "$display_tests/test-boot-splash-fade"
"$display_tests/test-boot-splash-fade"
# The logo layer holds its display link (a link only the run loop held was
# freed inside its -invalidate: QEMU aborted with the window not visible).
awk '/^- \(void\)(makeLink|dropLink)$/ { on = 1 } on { print } on && /^}$/ { on = 0; print "" }' \
  "$source_dir/ui/cocoa.m" > "$display_tests/link.inc"
cc -fno-objc-arc -Wall -Wextra -Werror -I"$display_tests" "$native_dir/Tests/display/test-boot-splash-link.m" \
  -framework Cocoa -framework QuartzCore -o "$display_tests/test-boot-splash-link"
"$display_tests/test-boot-splash-link"
# The start animation plays with macOS's Reduce motion on too.
awk '/^static void omacvm_intro_start\(void\)$/ { on = 1 } on { print } on && /^}$/ { exit }' \
  "$source_dir/ui/cocoa.m" > "$display_tests/intro-start.inc"
cc -fobjc-arc -Wall -Wextra -Werror -Wno-deprecated-declarations -I"$display_tests" "$native_dir/Tests/display/test-boot-splash-motion.m" \
  -framework Cocoa -framework QuartzCore -o "$display_tests/test-boot-splash-motion"
"$display_tests/test-boot-splash-motion"
# OmacVM: full screen is always macOS's own, in a Space of its own (beside the
# notch too: Omanotch fills the strip); a display the escape combo moved off
# the VM's Space is not pulled back by the VM's other window.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullscreen-own-space.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-head-key-same-space.patch"
"$native_dir/Tests/display/test-fullscreen-space.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: full screen without a Space of its own (test-fullscreen-space.sh)"
# OmacVM (#563): a click on another display's window keeps the pointer and the
# keys (that window gives the key straight back): no let-go and grab again,
# the Mac's cursor no longer shown and hidden at every click. Its rules' test,
# a check that the wiring checks fail on the code before, the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-key-handback-logic.patch"
"$native_dir/Tests/display/test-key-handback.sh" || \
  die "the rules for a click on another display's window fail their test (test-key-handback.sh)"
"$native_dir/Tests/display/test-key-handback.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a key hand-back wiring check passes without the patch (test-key-handback.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-key-handback.patch"
"$native_dir/Tests/display/test-key-handback.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a click on another display's window lets go of the pointer (test-key-handback.sh)"
# OmacVM: no events into QEMU once the display is cleaned up (the crash on
# Quit/shutdown); a full-screen start shows nothing until it is there.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-shutdown-events.patch"
"$native_dir/Tests/display/test-shutdown-events.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: events into QEMU after the display's cleanup (test-shutdown-events.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullscreen-start.patch"
"$native_dir/Tests/display/test-fullscreen-start.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a full-screen start shows its windowed frame (test-fullscreen-start.sh)"
# OmacVM: the start animation's clock starts when the window shows (a slow
# way into full screen, "Full screen including notch" on a MacBook, played it
# while the window was still transparent).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-splash-after-reveal.patch"
"$native_dir/Tests/display/test-splash-after-reveal.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the start animation runs while the window is hidden (test-splash-after-reveal.sh)"
# Experimental: the guest's pointer as the Mac's cursor (OMACVM_HW_CURSOR=1, the
# app's hidden macPointer setting), and its rules' test.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-hw-cursor-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-hw-cursor.patch"
"$native_dir/Tests/display/test-hw-cursor.sh"
grep -q 'omacvm_hwc_take(0, qemu_console_get_cursor(dcl->con), cocoaView,' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not hand the guest's pointer image to the Mac's cursor (hw-cursor patch)"
# Opt-in (OMACVM_GL_INPUT_FIRST=1): while input comes, the newest frame goes on screen.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-input-first.patch"
# The globe key on its own goes to the VM (not Emoji & Symbols) while it has the keyboard.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-globe-key.patch"
grep -q '^    omacvm_globe_init();$' "$source_dir/ui/cocoa.m" && grep -q 'if (omacvm_globe_event(event)) {' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not hand the globe key to the VM (globe-key patch)"
# OmacVM: no quit when AppKit's last window goes (a hidden full-screen run quit
# after a minute); a quit while the guest starts presses the power button again.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-quit-clean.patch"
"$native_dir/Tests/display/test-quit-clean.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: quits by itself or presses the power button once (test-quit-clean.sh)"
# OmacVM: guest sizes that fit Omarchy's scale presets (full screen a few
# rows shorter, black at the bottom of a window that still fills the area,
# so Omanotch finds it; a window in 20 point steps); last of the cocoa
# patches, and its logic's test.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-clean-size-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-clean-size.patch"
"$native_dir/Tests/display/test-clean-size.sh"
grep -q 'OmacVMSize clean = omacvm_clean_size(' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not size the guest for Omarchy's scales (clean-size patch)"
grep -q '\[\[self window\] setContentSize:area\];' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the full-screen window must fill the area (Omanotch), clean-size patch"
grep -q 'full = isFullscreen && omacvm_present_layer() &&' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: rows may be cut only with the IOSurface layer below a notch, clean-size patch"
awk '/^- \(void\)windowWillExitFullScreen:/ {on = 1} on && /setContentResizeIncrements/ {f = 1} on && /^}$/ {exit} END {exit !f}' \
  "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the full-screen aspect ratio must go before macOS puts the window back (the window shrank), clean-size patch"
# Touch ID's panel in the VM window's own process (OmacVM.app's dylib, ADR 0041).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-touchid-panel.patch"
grep -q 'dlsym(handle, "omacvm_touchid_panel_start")' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not load the Touch ID panel (touchid-panel patch)"
# Accessibility taken away: the full-grab tap goes at once, never enabled again
# (issue #192: enabling it again held the Mac's keys).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-tap-permission.patch"
"$native_dir/Tests/keys/test-tap-permission.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the full-grab tap stays without Accessibility (test-tap-permission.sh)"
# A borderless window (the tests' full screen) has no shadow, so macOS 26 draws
# no light rim around the display; windowed again with its shadow.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-borderless-no-rim.patch"
"$native_dir/Tests/display/test-borderless-rim.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a borderless window keeps its shadow and macOS 26's rim (test-borderless-rim.sh)"
# Up into Omanotch's strip in full screen below a notch: the guest's pointer goes
# into its hidden NOTCH output at once (one cursor at the edge, no flicker).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-notch-park-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-notch-park.patch"
"$native_dir/Tests/display/test-notch-park.sh"
grep -q '\[self omacvmParkInNotch:event view:self output:0\];' "$source_dir/ui/cocoa.m" && \
  grep -q '\[cocoaView omacvmParkInNotch:e view:self output:output\];' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m does not park the guest's pointer in NOTCH (notch-park patch)"
# Experimental, off by default (feature mac-ime, docs/adr/0043-mac-ime.md): the
# Mac's input methods type into the VM; nothing of it runs without
# OMACVM_IME_SOCKET (the app sets it only for a VM with the feature on).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-ime-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-ime.patch"
"$native_dir/Tests/keys/test-ime.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the Mac's input methods are not wired as tested (test-ime.sh)"
# Experimental FullPanel (issue #339), off unless OmacVM.app asks for one
# start (OMACVM_FULLPANEL=1: the VM's notch setting): full screen over the
# strip beside the notch on a display with one; external displays as before.
# AppKit lays the window out over the display (its menu bar reservation
# answered no), nothing of QEMU's window is hooked. After the other cocoa
# patches but App Nap's (it uses their full-screen sizes); its rules' test,
# then the wiring (also: nothing of the earlier version is left).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel.patch"
"$native_dir/Tests/display/test-fullpanel.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: FullPanel is not wired as tested (test-fullpanel.sh)"
# Every scale in FullPanel (#355): the guest a few pixels larger, at a size
# its scale fits, shown scaled onto the panel. Its sizes' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-scale-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-scale.patch"
"$native_dir/Tests/display/test-fullpanel-scale.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: FullPanel's scales are not wired as tested (test-fullpanel-scale.sh)"
# FullPanel's state lets go of a window that is freed (#402: a display's
# window closed when its display was unplugged crashed QEMU).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-window-gone.patch"
"$native_dir/Tests/display/test-fullpanel-window-gone.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: FullPanel's state outlives its window (test-fullpanel-window-gone.sh)"
# Opt-in (#350; OmacVM.app's hidden shareKeyboard sets OMACVM_KEYS_LAST=1):
# the full-grab tap at the end of macOS's event tap chain, so a keyboard
# sharing app (Synergy, Deskflow, Barrier, Input Leap) sees the keys first.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-keys-last.patch"
grep -q 'eventsTap = CGEventTapCreate(kCGHIDEventTap, place, kCGEventTapOptionDefault,' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the full-grab tap ignores OMACVM_KEYS_LAST (keys-last patch)"
"$native_dir/Tests/keys/test-keys-last.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the full-grab tap's place is not as tested (test-keys-last.sh)"
# The full-grab tap only when OmacVM may already control the computer: else
# macOS showed "... would like to control this Mac" at every VM start.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-tap-no-ask.patch"
"$native_dir/Tests/keys/test-tap-no-ask.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the full-grab tap is made (and asked for) without the permission (test-tap-no-ask.sh)"
# mac-ime (#357, from #655): a Shift change the VM took in the full-grab tap
# also goes on to macOS (an input method's lone-Shift switch watches the
# system's events), only while an input method has the keys; the input
# method gets it from the copy macOS gives back. Its rules' test, then the
# wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-ime-shift-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-ime-shift.patch"
"$native_dir/Tests/keys/test-ime-shift.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: Shift does not go on to macOS as tested (test-ime-shift.sh)"
# OmacVM.app's "Closing the window" (#358): Shut down, Keep running (the app
# hidden, the Dock icon brings it back), Ask. Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-close-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-close.patch"
"$native_dir/Tests/display/test-close.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: closing the window is not wired as tested (test-close.sh)"
# No frame copied for the window while it cannot be seen (hidden, minimised,
# covered, another Space); the newest one as it shows again.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-unseen.patch"
"$native_dir/Tests/display/test-present-unseen.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: frames are drawn for a window out of sight (test-present-unseen.sh)"
# A window out of sight keeps the slow refresh tick: its kept frame is no tick work.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-idle-refresh-unseen.patch"
"$native_dir/Tests/display/test-idle-refresh-unseen.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a frame kept for an unseen window keeps the tick fast (test-idle-refresh-unseen.sh)"
# The guest's modifier keys follow each event's flags, never flipped (#412:
# another Mac's keyboard through Universal Control got Shift pressed and
# released at once). Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-modifier-state-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-modifier-state.patch"
"$native_dir/Tests/keys/test-modifier-state.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the modifier keys are not set from the flags as tested (test-modifier-state.sh)"
# The guest's Caps Lock from its LEDs: a lock the guest lost (a new session, a
# restart inside the VM, a press before its keyboard started) comes back at the
# next event (#784); a virtio keyboard reports its start and, reset, no LED lit.
# Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-caps-lock-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-caps-lock.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-virtio-input-leds-reset.patch"
"$native_dir/Tests/keys/test-caps-lock.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: Caps Lock does not follow the guest's LED as tested (test-caps-lock.sh)"
# The VM's windows follow the Mac's displays once they settle: one update at a
# time from a timer, none while locked or asleep, inactive or 1 x 1 displays
# absent, full-screen tries per display (#428: a display gone while the Mac
# was locked made full-screen Spaces in a loop). Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-display-settle-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-display-settle.patch"
"$native_dir/Tests/display/test-display-settle.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: display changes are not settled as tested (test-display-settle.sh)"
# FullPanel after a display change: a full screen the change left below the
# notch (the built-in gone and back, an external display waking first) gets
# the strip again once the displays settle: one checked AppKit relayout of
# its tile, never a frame, a full-screen toggle or a Space. After
# display-settle (it waits for its updates). Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-retake-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-retake.patch"
"$native_dir/Tests/display/test-fullpanel-retake.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: FullPanel does not take the strip again as tested (test-fullpanel-retake.sh)"
# FullPanel for a full screen entered without the notch (#716: the lid
# closed at the start): the main window is armed late and takes the strip
# through the resume and the retake once its Space is on the MacBook's
# display. After the retake pair. Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-late-arm-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-fullpanel-late-arm.patch"
"$native_dir/Tests/display/test-fullpanel-late-arm.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: FullPanel does not arm a full screen late as tested (test-fullpanel-late-arm.sh)"
# OmacVM: the sound on its own real-time thread (OMACVM_AUDIO_THREAD=1): the
# HDA's DMA and the mixer no longer wait for the main loop (virgl).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-audio-own-thread.patch"
grep -q 'getenv("OMACVM_AUDIO_THREAD")' "$source_dir/audio/audio-rt.c" || \
  die "audio/audio-rt.c: the sound's own thread is missing (audio-own-thread patch)"
# Its tick follows the streams (the guest's DMA entries, the codec's buffer,
# the Mac's output buffer) instead of every 1 ms.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-audio-tick-follows-stream.patch"
grep -q 'audio_rt_update_period' "$source_dir/audio/audio-rt.c" || \
  die "audio/audio-rt.c: the sound thread's tick does not follow the streams (tick-follows-stream patch)"
# OmacVM: the microphone straight from CoreAudio instead of an SDL AudioQueue,
# whose start stopped the VM's sound until the microphone ran.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-mac-mic-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-mac-mic.patch"
grep -q 'mac_mic_start(' "$source_dir/audio/sdlaudio.c" || \
  die "audio/sdlaudio.c: recordings still go through SDL (mac-mic patch)"
# OmacVM: the VM's GPU work without the BQL (OMACVM_GPU_UNLOCKED=1, ADR 0046):
# the present BH on the main thread only, a GPU lock for the AppKit thread's
# own virgl draws, then the unlocked runs in virtio-gpu.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-bh-main-thread.patch"
grep -q 'aio_bh_new(iohandler_get_aio_context(),' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the present BH must run on the main loop thread (present-bh-main-thread patch)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-present-trim.patch"
grep -q 'present_trim_quarter = present_vsync' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the present's quarter-second trim is missing (present-trim patch)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-console-gl-render-lock.patch"
[[ $(grep -c 'qemu_console_gl_render_lock();' "$source_dir/ui/cocoa.m") == 2 ]] || \
  die "ui/cocoa.m: both AppKit draws of virgl textures must take the GPU lock (console-gl-render-lock patch)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-context-depth.patch"
grep -q 'bpp = qatomic_read(&gl_ctx_bpp);' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: virgl's GL contexts must not read the 2D surface (gl-context-depth patch)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-virtio-gpu-virgl-unlocked.patch"
grep -q 'getenv("OMACVM_GPU_UNLOCKED")' "$source_dir/hw/display/virtio-gpu-virgl.c" || \
  die "hw/display/virtio-gpu-virgl.c: the unlocked runs are missing (virtio-gpu-virgl-unlocked patch)"
# OmacVM: the stall watchdog tells a stall in one of those runs (the vCPUs run
# on) from one with the BQL held (the VM waits); it said "with the BQL held".
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-main-loop-stall-gpu-run.patch"
grep -q 'in a GPU run without the BQL' "$source_dir/util/main-loop.c" || \
  die "util/main-loop.c: the stall watchdog does not know GPU runs (main-loop-stall-gpu-run patch)"
# ... and tells threads apart by their Mach port (qemu_get_thread_id() is getpid() on macOS).
grep -q 'uintptr_t self = omacvm_thread_self();' "$source_dir/hw/display/virtio-gpu.c" || \
  die "hw/display/virtio-gpu.c: GPU runs are not kept to one thread (main-loop-stall-gpu-run patch)"
# OmacVM: a line in qemu.log and logs/vm-stalls when a vCPU stands still:
# blocked in macOS's kernel waiting for memory, or no Mac core for it (the
# user's 60 s freeze, 2026-10-28). Its logic and text are tested here.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-hvf-vcpu-stall-note.patch"
[[ $(grep -c 'hvf_stall_mark(cpu->accel);' "$source_dir/target/arm/hvf/hvf.c") == 2 ]] || \
  die "target/arm/hvf/hvf.c: hv_vcpu_run is not counted for the stall note (hvf-vcpu-stall-note patch)"
# OmacVM: the app menu says when the VM stood still, under the memory lines (the stall note's count).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-vm-stalls-menu.patch"
grep -q 'omacvm_stall_menu_line(&st, stall, sizeof(stall))' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the app menu's stall line is missing (cocoa-vm-stalls-menu patch)"
# OmacVM: stalls of 0.3 s to 2 s are counted too (logs/vm-stalls, omacvm check).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-main-loop-short-stalls.patch"
[[ $(grep -c 'stall_held_until(' "$source_dir/util/main-loop.c") == 3 ]] || \
  die "util/main-loop.c: the short stalls are not counted (main-loop-short-stalls patch)"
"$native_dir/Tests/vcpu/test-vcpu-stall.sh"
# OmacVM: "USB Devices…" in the app menu under Features… while the VM's USB
# switch is on: the launcher's list over the VM (USBRun.showList). After the
# vm-stalls patch: restart-desktop's hunk has Features… and the memory lines as
# its context.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-usb-menu.patch"
"$native_dir/Tests/display/test-usb-menu.sh"
[[ $(grep -A1 '^    omacvm_add_features_item(menu);$' "$source_dir/ui/cocoa.m") == *$'\n    omacvm_add_usb_item(menu);' ]] && \
  grep -q '\[NSApp yieldActivationToApplication:app\];' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m has no USB Devices... item under Features... in the app menu (usb-menu patch)"
# OmacVM: the Mac's cursor stays hidden over the VM: an empty image while
# hidden, set again on motion, and every 0.5 s while hidden, when another
# process or macOS showed it (the Mac's arrow over the guest's pointer,
# 2026-10-19). Rules and test: the pointer-start logic patch and
# test-pointer-start.sh above.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-cursor-stays-hidden.patch"
grep -q 'omacvm_cursor_image(omacvm_pointer_image(hw, omacvm_hwc_visible(&omacvm_hwc), hide));' "$source_dir/ui/cocoa.m" && \
  [[ $(grep -c '^    omacvm_cursor_again();$' "$source_dir/ui/cocoa.m") == 2 ]] && \
  grep -q '^    omacvm_cursor_watch(hide && !omacvm_test_pointer);$' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the hidden Mac cursor needs its empty image, set again on motion and while hidden (cursor-stays-hidden patch)"
# OmacVM, HDR (ADR 0049): the guest tone-maps into the window's display's
# headroom, which QEMU tells it over the display port; macOS does not tone-map
# again (PQ 203 nits stays the Mac's white). Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-hdr-headroom-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-hdr-headroom.patch"
"$native_dir/Tests/display/test-hdr-headroom.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the HDR headroom is not wired as tested (test-hdr-headroom.sh)"
# OmacVM, extra brightness (ADR 0050): the app's switch draws the guest's SDR
# frames up to 2x on an XDR display (a shader into extended linear sRGB
# surfaces, the layer with EDR). Its rules' and shader's tests (on Apple's
# software renderer), then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-extra-brightness-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-extra-brightness.patch"
"$native_dir/Tests/display/test-extra-brightness.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: extra brightness is not wired as tested (test-extra-brightness.sh)"
# OmacVM: partial present: only the box the guest changed since a surface's last
# draw is drawn into it again (the guest's flush rects; Linux 7.4 or OmacVM's
# virtio-gpu driver sends them). Its rules' test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-damage-logic.patch"
"$native_dir/Tests/display/test-present-damage.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a partial present wiring check passes without the patch (test-present-damage.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-damage.patch"
"$native_dir/Tests/display/test-present-damage.sh" || \
  die "the partial present's rules fail their test (test-present-damage.sh)"
"$native_dir/Tests/display/test-present-damage.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the partial present is not wired as tested (test-present-damage.sh)"
# OmacVM: the window's 8-bit surfaces lossless-compressed ('&BGA'): QEMU's draw
# and WindowServer's composite move fewer bytes; plain surfaces after a failure.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-lossless.patch"
"$native_dir/Tests/display/test-present-lossless.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the lossless surfaces are not wired as tested (test-present-lossless.sh)"
# OmacVM: the pointer's layer as bright as the frames with extra brightness
# (ADR 0054: the switch "Pointer on its own layer"; ADR 0050). Its rules'
# test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-bright-logic.patch"
"$native_dir/Tests/display/test-pointer-bright.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a pointer-brightness wiring check passes without the patch (test-pointer-bright.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-bright.patch"
"$native_dir/Tests/display/test-pointer-bright.sh" || \
  die "the pointer's brightness rules fail their test (test-pointer-bright.sh)"
"$native_dir/Tests/display/test-pointer-bright.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the pointer's brightness is not wired as tested (test-pointer-bright.sh)"
# OmacVM: "Pause drawing while hidden" (experimental, off by default): the
# guest's display agent is told when the main window has been out of sight
# for 2 s and turns that display off, so the guest stops drawing; seen again,
# at once, the last picture kept until the guest's first frame. Its rules'
# test, then the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-guest-pause-logic.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-guest-pause.patch"
"$native_dir/Tests/display/test-guest-pause.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: pausing the guest's drawing is not wired as tested (test-guest-pause.sh)"
# OmacVM: tiled present: a frame that changed little goes to WindowServer as
# a few tile layers over the last whole frame (OMACVM_GL_PRESENT_TILES=1).
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-tiles-logic.patch"
"$native_dir/Tests/display/test-present-tiles.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a tiled present wiring check passes without the patch (test-present-tiles.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-tiles.patch"
"$native_dir/Tests/display/test-present-tiles.sh" || \
  die "the tiled present's rules fail their test (test-present-tiles.sh)"
"$native_dir/Tests/display/test-present-tiles.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the tiled present is not wired as tested (test-present-tiles.sh)"
# OmacVM (#554): the guest's pointer layer over every display's window, not
# only the main one (with "Pointer on its own layer" every output has a
# cursor plane and the guest draws no pointer into its frames). Its rules'
# test, a check that the wiring checks fail on the code before, the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-heads-logic.patch"
"$native_dir/Tests/display/test-pointer-heads.sh" || \
  die "the pointer's place over other displays' windows fails its test (test-pointer-heads.sh)"
"$native_dir/Tests/display/test-pointer-heads.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a pointer-layer wiring check passes without the patch (test-pointer-heads.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-heads.patch"
"$native_dir/Tests/display/test-pointer-heads.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the pointer is not on every display's window as tested (test-pointer-heads.sh)"
# OmacVM: on two or more displays, a move over the VM while another app is in
# front gives the guest the pointer's place (no grab: the keyboard stays with
# that app). Its rule's test, a check that the wiring checks fail on the code
# before, the wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-hover-logic.patch"
"$native_dir/Tests/display/test-pointer-hover.sh" || \
  die "the pointer's place while another app is in front fails its test (test-pointer-hover.sh)"
"$native_dir/Tests/display/test-pointer-hover.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a pointer-hover wiring check passes without the patch (test-pointer-hover.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-pointer-hover.patch"
"$native_dir/Tests/display/test-pointer-hover.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the pointer's place while another app is in front is not wired as tested (test-pointer-hover.sh)"
# OmacVM: a console's GL texture made when it is first drawn, not at every
# switch: none while the guest shows a GL scanout (virgl) or for the
# placeholder behind the boot logo, so no upload under the BQL at a display
# off or on or a mode change. The sequences and the wiring fail on the code
# before, then pass.
"$native_dir/Tests/display/test-console-texture.sh" --self-test "$source_dir/ui/cocoa.m" "$source_dir/ui/console-gl.c" || \
  die "ui/cocoa.m: the console texture checks pass without the patch (test-console-texture.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-cocoa-gl-console-texture-lazy.patch"
"$native_dir/Tests/display/test-console-texture.sh" "$source_dir/ui/cocoa.m" "$source_dir/ui/console-gl.c" || \
  die "ui/cocoa.m: the console texture is not made when first drawn as tested (test-console-texture.sh)"
# OmacVM: the window's spare present surfaces volatile after 2 s out of
# sight (they leave QEMU's footprint); an emptied one is drawn whole. Its
# rules' test, a check that the wiring checks fail on the code before, the
# wiring.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-volatile-logic.patch"
"$native_dir/Tests/display/test-present-volatile.sh" || \
  die "the spare present surfaces' rules fail their test (test-present-volatile.sh)"
"$native_dir/Tests/display/test-present-volatile.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a volatile-surface wiring check passes without the patch (test-present-volatile.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-volatile.patch"
"$native_dir/Tests/display/test-present-volatile.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the spare present surfaces are not wired as tested (test-present-volatile.sh)"
# That patch moved omacvmWindowSeen:'s work into omacvmSight:: the out-of-sight
# skip must still be wired as present-unseen's test reads it.
"$native_dir/Tests/display/test-present-unseen.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: frames are drawn for a window out of sight after the volatile patch (test-present-unseen.sh)"
# OmacVM: the tiled present also when frames are shown when drawn (OMACVM_GL_VSYNC=0;
# ADR 0055's addendum of 2026-11-17): hidden test windows, whose display link never
# ticks, run tiles + partial present in check mode. The vsync present is unchanged.
"$native_dir/Tests/display/test-present-tiles-direct.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a tiles-when-drawn wiring check passes without the patch (test-present-tiles-direct.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-tiles-direct.patch"
"$native_dir/Tests/display/test-present-tiles-direct.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the tiled present when drawn is not wired as tested (test-present-tiles-direct.sh)"
# OmacVM: drag and drop of files into the VM (drag-drop, ADR 0069): with
# OMACVM_DROP_SOCKET the VM's windows take files and hand them, open, to the
# app. Its rules' test, a check that the wiring checks fail on the code
# before, the wiring. Before no-app-nap, which stays the last cocoa patch.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-drop-logic.patch"
"$native_dir/Tests/drop/test-drop.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a drag-drop wiring check passes without the patch (test-drop.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-drop.patch"
"$native_dir/Tests/drop/test-drop.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: drag and drop is not wired as tested, or its rules fail (test-drop.sh)"
# OmacVM: the Mac's display stays on while a video plays in the VM and its
# window can be seen (ADR 0070). Its rules' test, a check that the wiring
# checks fail on the code before, the wiring. Before no-app-nap.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-video-awake-logic.patch"
"$native_dir/Tests/display/test-video-awake.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a video-awake wiring check passes without the patch (test-video-awake.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-video-awake.patch"
"$native_dir/Tests/display/test-video-awake.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the display is not kept on for a video as tested, or its rules fail (test-video-awake.sh)"
# OmacVM: VM CPU clock saver (experimental, off by default; ADR 0073): with
# the app's switch on, the vCPU threads join a work interval of their own,
# so macOS sets their clock by their own load. Its rules' test, a check that
# the wiring checks fail on the code before, the wiring. Before no-app-nap.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-hvf-vcpu-clock-saver-logic.patch"
"$native_dir/Tests/vcpu/test-vcpu-clock-saver.sh" --self-test "$source_dir/accel/hvf/hvf-accel-ops.c" "$source_dir/ui/cocoa.m" || \
  die "a VM CPU clock saver wiring check passes without the patches (test-vcpu-clock-saver.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/qemu-hvf-vcpu-clock-saver.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-vcpu-clock-saver.patch"
"$native_dir/Tests/vcpu/test-vcpu-clock-saver.sh" "$source_dir/accel/hvf/hvf-accel-ops.c" "$source_dir/ui/cocoa.m" || \
  die "the VM CPU clock saver is not wired as tested, or its rules fail (test-vcpu-clock-saver.sh)"
# The wiring check reads only these two files, so no other file (audio/,
# other ui/ code) may reach the clock saver's group.
vcs_users="$(cd "$source_dir" && { grep -rl --include='*.c' --include='*.m' --include='*.h' 'qemu/omacvm-vcpu-clock-saver.h' . || true; } | sed 's|^\./||' | sort | tr '\n' ' ')"
[ "$vcs_users" = "accel/hvf/hvf-accel-ops.c ui/cocoa.m " ] || \
  die "only accel/hvf/hvf-accel-ops.c and ui/cocoa.m may include qemu/omacvm-vcpu-clock-saver.h (found: $vcs_users)"
# OmacVM: no frame shown in surfaces of the other colour (PQ in 8-bit sRGB
# ones or sRGB in PQ ones: held until the right ones are made), and HDR only
# in full screen (experimental, ADR 0074): the app's switch, the layout's
# "hdr_follow" for the guest, the headroom it is told while SDR. Its rules'
# test, a check that the wiring checks fail on the code before, the wiring.
# Before no-app-nap.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-hdr-follow-logic.patch"
"$native_dir/Tests/display/test-hdr-follow.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: an HDR-follow wiring check passes without the patches (test-hdr-follow.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-depth-hold.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-hdr-follow.patch"
# A new scanout depth's first frame is not drawn (Hyprland attaches an
# undrawn buffer to its format change): held until the guest's next frame.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-depth-first.patch"
"$native_dir/Tests/display/test-hdr-follow.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the depth hold, the first-frame hold or HDR only in full screen is not wired as tested (test-hdr-follow.sh)"
# OmacVM: touch on a touch display (#843): one recognizer per window takes
# every direct touch at touch-down (AppKit's mouse emulation made a scroll a
# drag, and taps misfired), the rules decide taps, scrolling, hold-drags and
# right clicks; a pinch's two fingers go to the guest's touch screen
# (virtio-multitouch, a touch screen only: no mouse's buttons, which took the
# tablet's clicks). Its rules' test, a check that the wiring checks fail on
# the code before, the wiring. Before no-app-nap.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-touch-logic.patch"
"$native_dir/Tests/touch/test-touch.sh" || \
  die "touch on a touch display fails its test (test-touch.sh)"
"$native_dir/Tests/touch/test-touch.sh" --self-test "$source_dir/ui/cocoa.m" "$source_dir/hw/input/virtio-input-hid.c" || \
  die "ui/cocoa.m: a touch wiring check passes without the patch (test-touch.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-virtio-multitouch-touch-only.patch"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-touch.patch"
"$native_dir/Tests/touch/test-touch.sh" "$source_dir/ui/cocoa.m" "$source_dir/hw/input/virtio-input-hid.c" || \
  die "ui/cocoa.m: touch on a touch display is not wired as tested (test-touch.sh)"
# OmacVM: a drawn frame that a tick of the vsync queue skips with none queued after it (a trim)
# goes on the layer at the next tick, unless a newer frame took it over: a scroll that a trim
# cuts off ends on screen too. The queue test fails on the code before, then passes.
"$native_dir/Tests/display/test-present-skip.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the queue test passes without the patch (test-present-skip.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-skipped-last.patch"
"$native_dir/Tests/display/test-present-skip.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a frame skipped last does not go on the layer as tested (test-present-skip.sh)"
# OmacVM: direct present: the guest's scanout IOSurface (virgl-scanout-iosurface.patch) as the
# layer's contents, without the present's draw.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-present-direct.patch"
# OmacVM: a mouse's Back and Forward buttons press Back and Forward in the
# guest (BTN_SIDE, BTN_EXTRA), not the middle button, and go up with the
# others when QEMU lets go of the pointer (omacom/try-omarchy#497). Its rules'
# test, a check that the wiring checks fail on the code before, the wiring.
# Before no-app-nap.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-mouse-buttons-logic.patch"
"$native_dir/Tests/display/test-mouse-buttons.sh" || \
  die "a mouse's other buttons fail their rules' test (test-mouse-buttons.sh)"
"$native_dir/Tests/display/test-mouse-buttons.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: a mouse-button wiring check passes without the patch (test-mouse-buttons.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-mouse-buttons.patch"
"$native_dir/Tests/display/test-mouse-buttons.sh" "$source_dir/ui/cocoa.m" "$source_dir/hw/input/virtio-input-hid.c" || \
  die "ui/cocoa.m: Back and Forward are not wired as tested (test-mouse-buttons.sh)"
# OmacVM: every held key goes up when the screen locks, the displays sleep or
# another user's session comes up: the modifiers follow key events only
# (modifier-state, #888), so a pointer event no longer lets go of one whose
# key-up went to the lock screen. The check fails on the code before, then the
# wiring. After display-settle (its lock watch), before no-app-nap.
"$native_dir/Tests/keys/test-keys-lock.sh" --self-test "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the lock let-go check passes without the patch (test-keys-lock.sh)"
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-keys-lock-let-go.patch"
"$native_dir/Tests/keys/test-keys-lock.sh" "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: the held keys do not go up at the lock as tested (test-keys-lock.sh)"
# OmacVM: no App Nap while the VM runs: with its window out of sight (screen
# locked, another Space) macOS slowed the whole VM to a few percent, and on
# macOS 27 clamped it to Utility QoS despite the activity.
patch -d "$source_dir" -p1 -f -i "$native_dir/patches/omacvm-cocoa-no-app-nap.patch"
grep -q 'beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: QEMU's window process must not be napped (no-app-nap patch)"
grep -qF 'registerDefaults:@{ @"NSAppSleepDisabled": @YES }' "$source_dir/ui/cocoa.m" || \
  die "ui/cocoa.m: QEMU's window process must opt out of App Nap (no-app-nap patch)"

virgl_root="$dependency_root/virglrenderer/$virgl_version"
angle_root="$dependency_root/angle/$angle_version"
epoxy_root="$dependency_root/libepoxy/$epoxy_version"
glib_root="$dependency_root/$PINNED_GLIB_ROOT"
pixman_root="$dependency_root/$PINNED_PIXMAN_ROOT"
slirp_root="$dependency_root/$PINNED_LIBSLIRP_ROOT"
libusb_root="$dependency_root/$PINNED_LIBUSB_ROOT"
sdl2_root="$dependency_root/$PINNED_SDL2_ROOT"
sdl3_root="$dependency_root/$PINNED_SDL3_ROOT"
gettext_root="$dependency_root/$PINNED_GETTEXT_ROOT"
pcre2_root="$dependency_root/$PINNED_PCRE2_ROOT"
zstd_root="$dependency_root/$PINNED_ZSTD_ROOT"
lz4_root="$dependency_root/$PINNED_LZ4_ROOT"
xz_root="$dependency_root/$PINNED_XZ_ROOT"
for directory in \
  "$angle_root" "$epoxy_root" \
  "$glib_root" "$pixman_root" "$slirp_root" "$libusb_root" "$sdl2_root" "$sdl3_root" \
  "$gettext_root" "$pcre2_root" "$zstd_root" "$lz4_root" "$xz_root"; do
  [[ -d $directory && ! -L $directory ]] || die "missing extracted dependency: $directory"
done

# Bottle pkg-config files contain Homebrew relocation placeholders. Point only
# this private build at the verified extracted headers and libraries.
sed -i '' "s|@@HOMEBREW_CELLAR@@/libepoxy/$epoxy_version|$epoxy_root|g" \
  "$epoxy_root/lib/pkgconfig/epoxy.pc"
for pc_file in "$angle_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|^prefix=/opt/homebrew$|prefix=$angle_root|" "$pc_file"
done

for pc_file in "$glib_root"/lib/pkgconfig/*.pc; do
  sed -i '' \
    -e "s|@@HOMEBREW_CELLAR@@/$PINNED_GLIB_ROOT|$glib_root|g" \
    -e "s|@@HOMEBREW_PREFIX@@/opt/gettext|$gettext_root|g" \
    "$pc_file"
done
for pc_file in "$pixman_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_PIXMAN_ROOT|$pixman_root|g" "$pc_file"
done
for pc_file in "$slirp_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_LIBSLIRP_ROOT|$slirp_root|g" "$pc_file"
done
for pc_file in "$pcre2_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_PCRE2_ROOT|$pcre2_root|g" "$pc_file"
done
for pc_file in "$libusb_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_LIBUSB_ROOT|$libusb_root|g" "$pc_file"
done
sed -i '' \
  -e "s|^prefix=@@HOMEBREW_PREFIX@@$|prefix=$sdl2_root|" \
  -e "s|^libdir=@@HOMEBREW_PREFIX@@/lib$|libdir=$sdl2_root/lib|" \
  -e "s|^includedir=@@HOMEBREW_PREFIX@@/include$|includedir=$sdl2_root/include|" \
  "$sdl2_root/lib/pkgconfig/sdl2-compat.pc"

# sdl2-compat loads SDL3 by this exact @loader_path name. Keeping a private
# build-time copy beside SDL2 also makes any configure probes independent of
# globally installed libraries.
install -m 0755 "$sdl3_root/lib/libSDL3.0.dylib" "$sdl2_root/lib/libSDL3.dylib"

ditto -x -k "$ninja_archive" "$tool_root"
ninja="$tool_root/ninja-$ninja_version.data/scripts/ninja"
[[ -f $ninja && ! -L $ninja ]] || die "pinned Ninja wheel is missing its executable"
chmod 0755 "$ninja"

pkg_config_libdir="$virgl_root/lib/pkgconfig:$epoxy_root/lib/pkgconfig:$angle_root/lib/pkgconfig:$glib_root/lib/pkgconfig:$pixman_root/lib/pkgconfig:$slirp_root/lib/pkgconfig:$sdl2_root/lib/pkgconfig:$pcre2_root/lib/pkgconfig:$libusb_root/lib/pkgconfig"
private_libraries="$virgl_root/lib:$epoxy_root/lib:$angle_root/lib:$glib_root/lib:$pixman_root/lib:$slirp_root/lib:$sdl2_root/lib:$gettext_root/lib:$pcre2_root/lib:$libusb_root/lib"

require_private_pkg_version() {
  local package=$1
  local expected=$2
  local actual

  actual=$(env PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
    pkg-config --modversion "$package" 2>/dev/null) || \
    die "private dependency set is missing pkg-config dependency: $package $expected"
  [[ $actual == "$expected" ]] || \
    die "$package version mismatch: expected $expected, got $actual"
}

require_private_pkg_version glib-2.0 2.88.3
require_private_pkg_version pixman-1 0.46.4
require_private_pkg_version slirp 4.9.4
require_private_pkg_version sdl2 2.32.70
require_private_pkg_version epoxy 1.5.11
require_private_pkg_version libusb-1.0 1.0.30

# Keep the exact graphics fixes, including GLES dual-source output for Alacritty.
virgl_source="$source_parent/$virgl_source_root"
virgl_tap="$source_parent/$virgl_tap_root"
virgl_patches=(
  virglrenderer-debug-init-logging.patch
  virglrenderer-default-debug-log.patch
  virglrenderer-macos-unified.patch
  virglrenderer-venus-metal-func-ptrs.patch
  virglrenderer-gallium-endian.patch
  virglrenderer-macos-a8-swizzle.patch
  virglrenderer-corefoundation-link.patch
  virglrenderer-a8-shader-swizzle.patch
  virglrenderer-a8-shader-swizzle-texture.patch
  virglrenderer-a8-unpack-alignment.patch
  virglrenderer-bgra-upload-swizzle-core.patch
  virglrenderer-msaa-assertion-fix.patch
  virglrenderer-ignore-surface0-clear.patch
  virglrenderer-venus-errno-debug.patch
  virglrenderer-macos-profile-forcing.patch
  virglrenderer-macos-egl-profile.patch
  virglrenderer-texture-swizzle-core.patch
  virglrenderer-bgra-unified.patch
  virglrenderer-core-profile-frag-datalocation.patch
  virglrenderer-macos-core-profile-fixes.patch
  virglrenderer-gles-dual-source-output.patch
)
for virgl_patch in "${virgl_patches[@]}"; do
  patch -d "$virgl_source" -p1 -f -i "$virgl_tap/patches/$virgl_patch"
done
verify_file_sha "Native OpenGL browser compatibility patch" "$virgl_native_patch" "$virgl_native_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_native_patch"
# OmacVM: texture() on an integer sampler (usampler2D, isampler2D) gave a vec4 that the
# shader then could not convert: the host's GL refused the shader and the guest's
# GL context stopped for good (Chrome's GPU process hung in Basemark Web 3.0).
verify_file_sha "Integer sampler shader patch" "$virgl_int_tex_patch" "$virgl_int_tex_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_int_tex_patch"
# Video decode on the Mac's media engine: guest VA-API -> VideoToolbox.
verify_file_sha "VideoToolbox video decode patch" "$virgl_videotoolbox_patch" "$virgl_videotoolbox_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_videotoolbox_patch"
# No texture transfer moves more bytes per row in GL than the guest's buffers hold.
verify_file_sha "Transfer row size patch" "$virgl_row_size_patch" "$virgl_row_size_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_row_size_patch"
# Video encode (H.264, HEVC) on the Mac's media engine: guest VA-API -> VTCompressionSession.
verify_file_sha "VideoToolbox video encode patch" "$virgl_vt_encode_patch" "$virgl_vt_encode_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_vt_encode_patch"
# OmacVM: a shader the Mac's GL refuses skips its draws instead of stopping the guest's
# whole context, and a context that does stop tells the guest (GL context reset).
verify_file_sha "Refused shader patch" "$virgl_skip_draws_patch" "$virgl_skip_draws_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_skip_draws_patch"
verify_file_sha "Context loss report patch" "$virgl_loss_report_patch" "$virgl_loss_report_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_loss_report_patch"
# OmacVM: two guest inputs the fuzzer found that crashed QEMU or asked for 4 GiB.
verify_file_sha "Shader variant NULL checks" "$virgl_null_variant_patch" "$virgl_null_variant_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_null_variant_patch"
verify_file_sha "Shader size limits" "$virgl_shader_limits_patch" "$virgl_shader_limits_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_shader_limits_patch"
# OmacVM: a Venus context the render server ended no longer leaves the guest waiting
# on fences forever.
verify_file_sha "Venus lost context fences" "$virgl_venus_lost_patch" "$virgl_venus_lost_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_venus_lost_patch"
# OmacVM: shaders reading gl_InstanceID (instanced WebGL) compile on Apple's core profile.
verify_file_sha "Core gl_InstanceID patch" "$virgl_instance_id_patch" "$virgl_instance_id_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_instance_id_patch"
# OmacVM: transform feedback ends with its own program bound (a guest could crash
# QEMU in Apple's glEndTransformFeedback).
verify_file_sha "Transform feedback end patch" "$virgl_xfb_end_patch" "$virgl_xfb_end_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_xfb_end_patch"
# OmacVM: stream output registers from the guest are checked (the fuzzer aborted QEMU).
verify_file_sha "Stream output checks patch" "$virgl_so_checks_patch" "$virgl_so_checks_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_so_checks_patch"
# OmacVM: a GL error after a guest command no longer stops the context.
verify_file_sha "GL error skip patch" "$virgl_gl_error_patch" "$virgl_gl_error_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_gl_error_patch"
# OmacVM: the guest must not make the Mac's GPU read or write outside a buffer (a GPU
# fault resets the GPU; on 2026-10-04 that panicked macOS). Buffer bindings, draw
# ranges and uniform blocks are checked before any GL call.
verify_file_sha "Buffer binding checks" "$virgl_buffer_checks_patch" "$virgl_buffer_checks_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_buffer_checks_patch"
verify_file_sha "Draw range checks" "$virgl_draw_checks_patch" "$virgl_draw_checks_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_draw_checks_patch"
verify_file_sha "Uniform buffer checks" "$virgl_ubo_checks_patch" "$virgl_ubo_checks_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_ubo_checks_patch"
# OmacVM: array indexes a guest shader computes stay inside their arrays.
verify_file_sha "Shader index clamp" "$virgl_index_clamp_patch" "$virgl_index_clamp_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_index_clamp_patch"
# OmacVM: a GL call the Mac's GL refuses keeps older state the checks above never saw.
# Vertex formats and buffer offsets the GL would refuse are refused first, uniform block
# arrays are bound as declared, and a GL error while a draw is set up skips the draw.
verify_file_sha "Vertex format checks" "$virgl_vertex_format_patch" "$virgl_vertex_format_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_vertex_format_patch"
verify_file_sha "Uniform buffer alignment" "$virgl_ubo_align_patch" "$virgl_ubo_align_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_ubo_align_patch"
verify_file_sha "Uniform block arrays" "$virgl_block_array_patch" "$virgl_block_array_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_block_array_patch"
verify_file_sha "Draw GL error check" "$virgl_draw_error_patch" "$virgl_draw_error_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_draw_error_patch"
verify_file_sha "Unused first vertex input" "$virgl_vertex_unused_patch" "$virgl_vertex_unused_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_vertex_unused_patch"
# OmacVM: guest resources have a memory budget against a runaway guest (OMACVM_GPU_MEMORY_MB, default
# three quarters of the Mac's memory); below it virgl-darwin-memory-pressure.patch asks macOS, and
# virgl-gpu-guard-desktop-reserve.patch keeps its last part for the VM's desktop.
verify_file_sha "Resource memory budget" "$virgl_memory_budget_patch" "$virgl_memory_budget_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_memory_budget_patch"
# OmacVM: QEMU's resource and transfer commands are flushed (Apple's GL keeps unflushed texture memory).
verify_file_sha "Control queue flush" "$virgl_queue_flush_patch" "$virgl_queue_flush_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_queue_flush_patch"
# OmacVM: Venus devices always get robust buffer access where the host device has it.
verify_file_sha "Venus robust buffer access" "$virgl_venus_robust_patch" "$virgl_venus_robust_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_venus_robust_patch"
# OmacVM: a resource the budget refused loses (and tells) the context that made it.
verify_file_sha "Budget context loss" "$virgl_budget_loss_patch" "$virgl_budget_loss_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_budget_loss_patch"
# OmacVM: Venus device memory and shm blobs count against the same budget.
verify_file_sha "Venus memory budget" "$virgl_venus_budget_patch" "$virgl_venus_budget_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_venus_budget_patch"
# Test runtimes only (tests/graphics/context-loss.sh): refuse marked shaders on demand.
if [[ ${OMACVM_RUNTIME_TEST_HOOKS:-} == 1 ]]; then
  log "Adding the test-only shader fault hook (OMACVM_RUNTIME_TEST_HOOKS=1)"
  verify_file_sha "Shader fault test hook" "$virgl_test_fault_patch" "$virgl_test_fault_patch_sha256"
  patch -d "$virgl_source" -p1 -f -i "$virgl_test_fault_patch"
fi
# OmacVM GPU: eventfd for the sync thread on macOS; Venus render server in process.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-thread-sync.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-fence-wait.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-venus-in-process.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-fence-waiting-ctx.patch"
# OmacVM GPU: fences are polled when the sync thread cannot start.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-thread-sync-fallback.patch"
# OmacVM Venus: the Vulkan loader and driver come from the app's runtime.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-vulkan-beside.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-stream-sockets.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-venus-heap-check.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-venus-metal-entrypoints.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-venus-ext-table.patch"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-venus-host-pages.patch"
# OmacVM Venus: a KosmicKrisp without a usable device falls back to MoltenVK.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-kosmickrisp-fallback.patch"
# OmacVM: where virglrenderer and Apple's core profile disagree (ADR 0019). Each gap made
# one shader or draw stop the guest's whole GL context: the app drew black from then on.
verify_file_sha "Core profile GLSL version patch" "$virgl_shader_core_glsl_version_patch" "$virgl_shader_core_glsl_version_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_shader_core_glsl_version_patch"
verify_file_sha "Shadow lod extension patch" "$virgl_shader_shadow_lod_patch" "$virgl_shader_shadow_lod_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_shader_shadow_lod_patch"
verify_file_sha "Integer outputs patch" "$virgl_shader_int_outputs_patch" "$virgl_shader_int_outputs_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_shader_int_outputs_patch"
verify_file_sha "Blitter GLSL version patch" "$virgl_blitter_core_glsl_version_patch" "$virgl_blitter_core_glsl_version_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_blitter_core_glsl_version_patch"
verify_file_sha "Blitter integer multisample patch" "$virgl_blitter_integer_msaa_patch" "$virgl_blitter_integer_msaa_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_blitter_integer_msaa_patch"
verify_file_sha "Framebuffer without attachments patch" "$virgl_framebuffer_no_attachments_patch" "$virgl_framebuffer_no_attachments_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_framebuffer_no_attachments_patch"
verify_file_sha "Sampler limit patch" "$virgl_caps_sampler_limit_patch" "$virgl_caps_sampler_limit_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_caps_sampler_limit_patch"
# OmacVM GPU: the sync thread does not test fences while the render thread runs commands.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-fence-wait-busy.patch"
# OmacVM GPU: guest GPU memory follows the Mac's memory pressure; status file for the app.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-memory-pressure.patch"
# OmacVM GPU: the budget's last part is kept for the VM's desktop (Hyprland, the shell): the app
# that fills the memory loses its GPU context, not the compositor. Its rules on their own first.
"$native_dir/Tests/virgl/test-gpu-guard-policy.sh"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-gpu-guard-desktop-reserve.patch"
# OmacVM Venus: MoltenVK cannot compile zero-initialized workgroup memory.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-venus-moltenvk-zero-init.patch"
# OmacVM: a compositor's dma-buf import (a Vulkan window) no longer ends its context on macOS OpenGL.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-set-type-without-egl.patch"
# OmacVM: a draw binds its GL program only when it changed (Apple's GL rebuilds its draw state
# on every glUseProgram; WebGL pages with one draw per object paid that on each draw).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-use-program-cache.patch"
# OmacVM: a lost app's dropped buffer keeps an empty 1x1 stand-in, so the compositor that shows it
# is not lost too (a black VM); the log names the apps' share when an app stops there.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-gpu-guard-dropped-placeholder.patch"
# OmacVM: at critical memory pressure an app may replace its buffers and grow by a grace (a 32nd
# of the Mac's memory) past what was in use when critical began: every new big buffer cost the app
# its context before, so Chrome at 5K was lost again at each window as long as critical lasted.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-gpu-guard-critical-grace.patch"
# OmacVM: on Apple's GL (no ARB_vertex_attrib_binding) a draw sets its vertex attributes
# and index buffer, and selects its shaders, only when they changed.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-legacy-vertex-cache.patch"
# OmacVM: an index buffer's index range is read back once per write, not on every indexed
# draw (the range check read the same indices tens of thousands of times a frame).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-index-range-cache.patch"
# OmacVM: the video encoder's frames finish beside QEMU's main loop (it waited 12-40 ms for
# the media engine on every frame: screen recording took the VM's sound and display with it);
# a guest fence waits for the frames closed before it.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-videotoolbox-encode-async.patch"
# OmacVM: decoded video fills the guest's whole plane textures (Mesa rounds them up to 16): the
# rows past the picture repeat its last row instead of staying zero, a green bar at the bottom.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-video-plane-edge.patch"
# OmacVM: big texture uploads go through a pixel unpack buffer (one CPU copy instead of three
# steps: a frozen screen in screenshot mode uploads a whole display per frame).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-transfer-upload-pbo.patch"
# OmacVM: shader constants go through uniform buffers, one upload per submit and one range
# bound per draw (Apple's GL redoes much of its draw setup after every glUniform call).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-const-uniform-buffer.patch"
# OmacVM: Vulkan windows without a copy (ADR 0047, vkWindowsNoCopy): a Vulkan window's buffer is
# an IOSurface that OpenGL binds; the GPU re-strides it into the window's texture (no CPU copy).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-vulkan-windows-iosurface.patch"
# OmacVM: a GL context is flushed before vrend switches away from it (CGL's make-current does not
# flush, and the next context's wait for its fence did not wait: Vulkan windows a frame late, #499).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-darwin-context-switch-flush.patch"
# OmacVM: no swizzle on a sampler in the GLSL (Mesa's VA-API video compositor reads its alpha that
# way; the Mac refused the shader, so frames VA-API converts to RGB, Chrome's decoder output, were black).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-sampler-swizzle.patch"
# OmacVM: a stage's constant buffer 0 bound as a guest buffer is its constants (Mesa's VA-API video
# compositor binds its colour matrix that way; the shader read zeros, so converted frames were black).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-const-buffer0-resource.patch"
# OmacVM: a plain 2D view behind a sampler the shader declares 2D_ARRAY is sampled as 2D (Mesa's
# VA-API video compositor declares its planes so; GL read nothing there: converted frames were black).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-array-sampler-2d-view.patch"
# OmacVM: two views of one texture with different swizzles in one draw each get their own, in the
# shader (GL keeps one per texture: U read V in Mesa's VA-API video compositor, wrong colours).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-view-swizzle-shared-texture.patch"
# OmacVM: only the decoded picture of an AV1 or VP9 frame is copied (VideoToolbox's AV1 frame is as
# large as Mesa's surface: its extra rows showed as a green bar in Chrome's hardware decoding).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-video-picture-size.patch"
# OmacVM: decoded pictures finish beside QEMU's GPU thread (it waited for the media engine on every
# picture: Chrome's 4K hardware decoding dropped frames); planes and fences wait for their pictures.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-videotoolbox-decode-async.patch"
# OmacVM: an AV1 picture with film grain also goes into the buffer the guest shows (Chrome shows
# another buffer than it decodes into: on M3/M4 Macs it showed one the Mac never wrote).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-video-av1-film-grain.patch"
# OmacVM: a program whose VirglBlock the GL reports too small (or whose size query fails) is
# refused like a failed link, its draws skipped; an assert aborted QEMU there (#547).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-sysval-block-check.patch"
# OmacVM: info logs and a pipeline's validate status start set: a GL that refuses calls writes
# nothing, and the log lines printed stack bytes, a false pipeline error stopped the app's context.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-query-results-init.patch"
# OmacVM: a query result the GL does not answer (never begun, still running, a GL refusing
# calls) reaches the guest as done with 0; it got host stack bytes, or a wait for ever.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-query-result-unanswered.patch"
# OmacVM: separable shaders redeclare the gl_PerVertex blocks they use: Apple's GL linked none
# of them, so every draw of an app that uses program pipelines was skipped (#567).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-separable-pervertex.patch"
# OmacVM: a program pipeline the GL finds invalid in the current state (sampler units not
# set yet, an incomplete framebuffer) is logged; it ended the guest app's whole context.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-pipeline-validate-log.patch"
# OmacVM: a desktop GL without cull distances (the Mac's 4.1) still writes clip distances
# (gl_ClipDistance, user clip planes), and a last tessellation evaluation shader gets its y
# prescale and transform feedback (#589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-clip-distances.patch"
grep -q 'return ctx->cfg->has_cull_distance || !ctx->cfg->use_gles;' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'key->ucp_enabled = sub_ctx->rs_state.clip_plane_enable != 0;' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend: clip distances still need cull distances (shader-clip-distances patch)"
# OmacVM: GL_ARB_arrays_of_arrays only where the GL has it (the Mac's has not, #589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-arrays-of-arrays.patch"
[[ $(grep -c 'use_gles && ctx->cfg->has_arrays_of_arrays' "$virgl_source/src/vrend/vrend_shader.c") == 3 ]] && \
  grep -q 'if (!ctx.cfg->use_gles && ctx.cfg->has_arrays_of_arrays &&' "$virgl_source/src/vrend/vrend_shader.c" || \
  die "vrend_shader.c: ARB_arrays_of_arrays still required without the extension (shader-arrays-of-arrays patch)"
# OmacVM: the guest gets the tessellation shaders' output limits on a GL without atomic
# counters (they were 0 on the Mac: its Mesa refused whole tessellation programs, #589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-caps-tess-outputs.patch"
grep -q 'glGetIntegerv(GL_MAX_TESS_CONTROL_OUTPUT_COMPONENTS, &max);' "$virgl_source/src/vrend/vrend_renderer.c" && \
  ! grep -q 'GL_MAX_TESS_CONTROL_TOTAL_OUTPUT_COMPONENTS' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend_renderer.c: the tessellation output limits are still asked under atomic counters (caps-tess-outputs patch)"
# OmacVM: separable patch varyings take no location on desktop GL (Apple's GL refuses one and
# matches them by the order of their names: names zero-padded, every one from 0 declared);
# they were refused and their draws skipped (#589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-separable-patch-varyings.patch"
grep -q 'static void emit_patch_fill(const struct dump_ctx \*ctx,' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'key->separable_out = 1;' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend_shader.c, vrend_renderer.c: separable patch varyings still take a location (patch-varyings patch)"
# OmacVM: on a desktop GL without cull distances a tessellation control shader passes its
# clip distances to the evaluation shader as plain varyings (omacvm_clip0[]): gl_ClipDistance
# in gl_out[] or gl_in[] made Apple's Metal pipeline build fail, the draws ran on its CPU
# vertex path and its shader compiler crashed (#589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-tess-clip-varyings.patch"
grep -q 'static int tcs_clip_varyings(const struct dump_ctx \*ctx)' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'emit_buff(glsl_strbufs, "omacvm_clip%d\[gl_InvocationID\].%c = clip_dist_temp\[%d\].%c;\\n",' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'if (clip_dist && !tcs_clip)' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'if (ctx->num_in_clip_dist && !tes_clip) {' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'if (gl_in && tes_clip_varyings(ctx)) {' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'key->tess_clip_in = type == PIPE_SHADER_TESS_EVAL' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend_shader.c: tessellation shaders still pass clip distances in gl_out[]/gl_in[] on the Mac (tess-clip-varyings patch)"
# OmacVM: ... and so does a vertex shader before an evaluation shader without a control
# shader (omacvm_clip0): gl_ClipDistance in its gl_PerVertex block failed the same way and
# the draws drew nothing on the M1 Max's GPU (#589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-vs-tes-clip-varyings.patch"
grep -q 'static int vs_clip_varyings(const struct dump_ctx \*ctx)' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'emit_buff(glsl_strbufs, "omacvm_clip%d.%c = clip_dist_temp\[%d\].%c;\\n",' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q '(prev->type == PIPE_SHADER_VERTEX && !key->tcs_present)) &&' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend_shader.c: a vertex shader still passes clip distances to an evaluation shader in gl_PerVertex on the Mac (vs-tes-clip-varyings patch)"
# OmacVM: ... and a separable control shader writes the padding patch varyings it declares
# (patch-varyings patch): never written, Apple's Metal pipeline build failed, the draws ran on
# its CPU vertex path and its shader compiler crashed now and then (#589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-separable-patch-fill-writes.patch"
grep -q 'static uint64_t patch_fill_mask(' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q '"patch%02d = vec4(0.0);\\n"' "$virgl_source/src/vrend/vrend_shader.c" || \
  die "vrend_shader.c: a separable control shader still leaves its padding patch varyings unwritten (patch-fill-writes patch)"
# OmacVM: a temp the guest indexes at run time without an ARRAY declaration is a GLSL array:
# the guest's Mesa sends clip distances written in a loop that way, and "temp18[i].x" on a
# plain vec4 did not compile on the Mac, so those draws were skipped (#589).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-indirect-temps.patch"
grep -q 'static int lowest_indirect_temp(const struct dump_ctx \*ctx, int first, int last)' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'get_temp(ctx, dst_reg->Register.Indirect, dst_reg->Indirect.Index, dst_reg->Register.Index,' "$virgl_source/src/vrend/vrend_shader.c" || \
  die "vrend_shader.c: a temp indexed at run time without ARRAY is still a single vec4 (indirect-temps patch)"
# OmacVM: ... and a vertex shader before a control shader (omacvm_vclip0, its own names: the
# control shader writes omacvm_clip0 itself): with gl_ClipDistance[4..7] in its gl_PerVertex
# block the M4's and M1 Max's GPUs drew nothing (#692).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-vs-tcs-clip-varyings.patch"
grep -q 'static int clip_varyings_in(const struct dump_ctx \*ctx, const char \*\*name)' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'return ctx->key->tcs_present ? "omacvm_vclip" : "omacvm_clip";' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'key->vs_clip_in = type == PIPE_SHADER_TESS_CTRL && prev->type == PIPE_SHADER_VERTEX &&' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend_shader.c: a vertex shader still passes clip distances to a control shader in gl_PerVertex on the Mac (vs-tcs-clip-varyings patch)"
# OmacVM: the guest's Mesa copies clip distances written in a loop back from TEMP[18] only, so
# distances 4..7 never reached the output (the M4 did not clip, the M1 Max drew nothing): the
# GLSL copies the next temp too while the shader never writes that output itself (#692).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-shader-clip-copyback.patch"
grep -q 'static void emit_guest_clip_copyback(struct dump_ctx \*ctx, const struct tgsi_full_instruction \*inst)' "$virgl_source/src/vrend/vrend_shader.c" && \
  grep -q 'emit_buff(&ctx->glsl_strbufs, "clip_dist_temp\[1\] = vec4(temp%d\[%d\]);\\n", range->first,' "$virgl_source/src/vrend/vrend_shader.c" || \
  die "vrend_shader.c: clip distances 4..7 written in a loop still stay in the guest's temp (clip-copyback patch)"
# OmacVM: a texture the guest samples at a smaller size than it is (a NOP payload from its VA-API
# driver for video planes Mesa rounds up to 16): apps that sample the planes showed the picture
# squeezed with its last row repeated as a strip at the bottom.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-resource-logical-size.patch"
# OmacVM: a decoder's VideoToolbox session starts, changes and ends on its own queue, never on
# QEMU's GPU thread (1.6 s there when macOS was short of memory, 2026-10-28), and a decoded
# picture has one time limit (OMACVM_VIDEO_GIVEUP_MS, 250 ms) for the waits and fences behind it.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-videotoolbox-session-queue.patch"
grep -q 'dispatch_async_f(codec->dec_q, codec, dec_end_on_queue)' "$virgl_source/src/vrend/virgl_video_vt.c" || \
  die "virgl_video_vt.c: VideoToolbox sessions are not on the decoders' queues (session-queue patch)"
# OmacVM Venus: what a guest's Vulkan calls hand the Mac's driver is checked first: Metal
# under KosmicKrisp and MoltenVK ends QEMU's process on what it cannot make (ADR 0065, #598).
# The emulated LINEAR modifier asks the host with INPUT_ATTACHMENT (Zink's linear render
# target), image descriptions, binds and layout queries stay inside the driver's own limits,
# views and samplers inside their image, buffer and enums.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-linear-modifier-usage.patch"
grep -q 'pImageFormatInfo->usage = vkr_physical_device_linear_usage(' "$virgl_source/src/venus/vkr_physical_device.c" || \
  die "vkr_physical_device.c: the LINEAR modifier question still leaves out INPUT_ATTACHMENT (linear-modifier-usage patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-image-limits.patch"
grep -q 'if (!vkr_image_info_ok(dev->physical_device, args->pCreateInfo, why, sizeof(why))) {' "$virgl_source/src/venus/vkr_image.c" || \
  die "vkr_image.c: vkCreateImage does not check the image against the driver's limits (image-limits patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-view-limits.patch"
grep -q 'if (!vkr_image_view_ok(dev->physical_device, args->pCreateInfo, why, sizeof(why))) {' "$virgl_source/src/venus/vkr_image.c" && \
  grep -q 'if (!vkr_buffer_view_ok(vkr_device_from_handle(args->device), args->pCreateInfo, why,' "$virgl_source/src/venus/vkr_buffer.c" || \
  die "vkr_image.c, vkr_buffer.c: views are not checked against their image and buffer (view-limits patch)"
# What else a guest's commands ended QEMU's process with now ends only the app's Venus context
# (ADR 0065, #624): proc table entries are never NULL (a command of a Vulkan version or extension
# the app's device lacks reaches a stub), the asserts a guest reached are refusals, and buffer
# binds stay inside their memory.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-missing-entries.patch"
grep -q 'vkr_device_proc_table_fill_missing(&dev->proc_table);' "$virgl_source/src/venus/vkr_device.c" && \
  grep -q 'vkr_physical_device_init_missing_entries(physical_dev);' "$virgl_source/src/venus/vkr_physical_device.c" || \
  die "vkr_device.c, vkr_physical_device.c: missing proc table entries are not stubbed (missing-entries patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-guest-asserts.patch"
grep -q 'if (!object_array_ids_unique(ctx, count, obj_type, handle_size, obj_id_handles))' "$virgl_source/src/venus/vkr_common.c" && \
  grep -q 'vkr_context_refuse(ctx, true, "vkImportSemaphoreResourceMESA",' "$virgl_source/src/venus/vkr_queue.c" || \
  die "vkr_common.c, vkr_queue.c: guest values still reach vkr's asserts (guest-asserts patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-buffer-binds.patch"
grep -q 'if (!vkr_buffer_bind_ok(vkr_buffer_from_handle(args->buffer),' "$virgl_source/src/venus/vkr_buffer.c" && \
  grep -q 'const uint64_t limit = align64(res->memory_size, getpagesize());' "$virgl_source/src/venus/vkr_device_memory.c" || \
  die "vkr_buffer.c, vkr_device_memory.c: buffer binds are not checked against their memory (buffer-binds patch)"
# A lost Venus context counts in the status file like a lost GL one, with its app's name and
# cause (venus, or guard after a budget refusal); a context the guest was closing does not
# (#624's gap; tracks: ghostty-gpu venus-loss).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-lost-context-count.patch"
grep -q 'virgl_gpu_budget_venus_lost(name, guard ? "guard" : "venus");' "$virgl_source/src/venus/vkr_context.c" && \
  grep -q 'vrend_memory_take_venus_losses();' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vkr_context.c, vrend_renderer.c: a lost Venus context is not counted in the status file (venus-lost-context-count patch)"
# Guest indices, counts, offsets and enum values reach the Mac's driver only inside what they
# name, one patch per class (ADR 0065, "Indices, counts and offsets"; #624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-command-limits.patch"
grep -q 'vkr_physical_device_init_limits(physical_dev);' "$virgl_source/src/venus/vkr_physical_device.c" && \
  grep -q 'vkr_first_count_ok(args->firstViewport, args->viewportCount, max),' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_physical_device.c, vkr_command_buffer.c: vkCmd* indices and offsets are not bounded (command-limits patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-descriptor-limits.patch"
grep -q 'vkr_descriptor_writes_ok(dispatch, "vkUpdateDescriptorSets", dev, NULL,' "$virgl_source/src/venus/vkr_descriptor_set.c" && \
  grep -q 'vkr_cmd_sets_ok(dispatch->data, "vkCmdBindDescriptorSets",' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_descriptor_set.c, vkr_command_buffer.c: descriptor writes and binds are not checked (descriptor-limits patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-render-pass-limits.patch"
grep -q 'vkr_metal_max_vertex_amplification());' "$virgl_source/src/venus/vkr_physical_device.c" && \
  grep -q 'vkr_render_pass_begin_ok(dispatch->data, "vkCmdBeginRenderPass",' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_physical_device.c, vkr_command_buffer.c: render passes and view counts are not checked (render-pass-limits patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-pipeline-limits.patch"
grep -q 'if (!vkr_graphics_pipeline_ok(dev->physical_device, &args->pCreateInfos\[i\], why,' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'stage 0x%x: specialization constant %u in two entries' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_pipeline.c: pipeline create infos are not checked (pipeline-limits patch)"
# Commands come where Vulkan allows them: a draw in a pass with a pipeline, a pass begun once and
# ended where it began, a recording command buffer (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-command-state.patch"
grep -q 'if (!vkr_cmd_draw_ok(dispatch, args->commandBuffer, "vkCmdDraw"))' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q 'cmd->state.recording = false;' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_command_buffer.c: commands are not checked against the command buffer's state (command-state patch)"
# Guest SPIR-V passes a structural scan before the Mac's shader compilers (#624); the scan on its
# own first, fuzzed on the CPU under the sanitizers.
"$native_dir/Tests/virgl/fuzz-venus-spirv.sh"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-spirv-scan.patch"
grep -q 'vkr_spirv_scan(args->pCreateInfo->pCode, args->pCreateInfo->codeSize, why, sizeof(why));' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'vkr_spirv_bindings_ok(spirv, entry, vkr_layout_has, layout, &set, &binding);' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'vkr_spec_lookup(const void \*data, uint32_t spec_id, uint32_t \*value, uint32_t \*size)' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'e->vals\[order\[i\].id\] = spec_op_value(e, &info->spec_ops\[order\[i\].id\]);' "$virgl_source/src/venus/vkr_spirv.c" || \
  die "vkr_pipeline.c, vkr_spirv.c: guest SPIR-V is not scanned or spec constant operations not evaluated (spirv-scan patch)"
# Copies, blits and resolves name texels inside their images and bytes inside their buffers (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-copy-regions.patch"
grep -q 'vkr_cmd_buffer_image_ok(args->srcBuffer, args->dstImage, &r2),' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  [[ -s $virgl_source/src/venus/vkr_format_extent.h ]] || \
  die "vkr_command_buffer.c: copy regions are not checked (copy-regions patch)"
# Attachment formats are ones the Mac's device renders to (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-pipeline-formats.patch"
grep -q 'if (!vkr_rendering_formats_ok(physical_dev, rendering->colorAttachmentCount,' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q '!vkr_subpass_formats_ok(physical_dev, i, refs, n,' "$virgl_source/src/venus/vkr_render_pass.c" || \
  die "vkr_pipeline.c, vkr_render_pass.c: attachment formats are not checked (pipeline-formats patch)"
# A submit's chained arrays fit its counts, frees name objects of their pool once,
# dedicated memory goes before its image or buffer, replies carry zeros where nothing was
# written, guest threads stay inside one budget, and a pass's image views live while it is
# open (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-submit-counts.patch"
grep -q 'if (!vkr_submit_chain_ok(dispatch, "vkQueueSubmit", i, submit->pNext,' "$virgl_source/src/venus/vkr_queue.c" || \
  die "vkr_queue.c: a submit's chained counts are not fitted (submit-counts patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-pool-frees.patch"
grep -q 'if (obj->pool != pool || obj->free_stamp == stamp) {{' "$virgl_source/src/venus/vkr_device_object.py" || \
  die "vkr_device_object.py: frees are not checked against their pool (pool-frees patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-dedicated-memory.patch"
grep -q 'if (!vkr_device_memory_dedicated_ok(mem, image->dedicated,' "$virgl_source/src/venus/vkr_image.c" && \
  grep -q 'vkr_dedicated_memory_freed(mem_dev, dedicated, true);' "$virgl_source/src/venus/vkr_device_memory.c" || \
  die "vkr_image.c, vkr_device_memory.c: dedicated memory is not linked to its target (dedicated-memory patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-temp-zero.patch"
grep -q 'if (dec->zero_temp)' "$virgl_source/src/venus/vkr_cs.h" && \
  grep -q 'cmd_flags & VK_COMMAND_GENERATE_REPLY_BIT_EXT;' "$virgl_source/src/venus/venus-protocol/vn_protocol_renderer_dispatches.h" || \
  die "vkr_cs.h: a reply's temporary memory is not zeroed (temp-zero patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-thread-budget.patch"
grep -q 'virgl_thread_budget_take("thread of a new Venus ring")' "$virgl_source/src/venus/vkr_ring.c" && \
  grep -q 'virgl_thread_budget_take("render worker of a new Venus context")' "$virgl_source/server/render_worker.c" || \
  die "vkr_ring.c, render_worker.c: guest threads are not budgeted (thread-budget patch)"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-pass-views.patch"
grep -q '!vkr_cmd_views_ok(dispatch->data, "vkCmdEndRendering", cmd->views, cmd->view_count))' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_command_buffer.c: a pass's image views are not checked (pass-views patch)"
# A test hook stops a guest call between vkr and the driver (the cross-ring tests, #624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-test-pause.patch"
grep -q 'vkr_test_pause("pipeline");' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_pipeline.c: no test pause hook (test-pause patch)"
# The rings of one app take turns on its objects; pipeline calls run beside them with their
# objects pinned (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-ring-lock.patch"
grep -q 'const bool locked = vkr_context_lock(ctx);' "$virgl_source/src/venus/vkr_ring.c" && \
  grep -q 'if (!vkr_pins_begin(ctx, &pins, "vkCreateGraphicsPipelines", args->device,' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_ring.c, vkr_pipeline.c: rings of one app do not take turns (ring-lock patch)"
# Command buffers hold the image views, framebuffers and render passes their passes named (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-command-holds.patch"
grep -q 'if (vkr_device_object_held(ctx, obj, ctx->on_worker_thread))' "$virgl_source/src/venus/vkr_device.c" && \
  grep -q 'vkr_cmd_unhold_all(cmd);' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_device.c, vkr_command_buffer.c: command buffers do not hold their views (command-holds patch)"
# A primary holds the secondaries it executed; a freed one waits in the driver for it (#676).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-secondary-holds.patch"
grep -q 'vkr_command_pool_destroy(ctx, pool->device, pool, true);' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q 'if (vkr_device_object_held(ctx, &obj->base, true)) {{' "$virgl_source/src/venus/vkr_device_object.py" || \
  die "vkr_command_buffer.c, vkr_device_object.py: primaries do not hold their secondaries (secondary-holds patch)"
# A structure type twice in a chain vkr checks is refused: vkr reads the first, the drivers the
# last (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-chain-repeats.patch"
grep -q 'vkr_chain_repeat(const void \*chain)' "$virgl_source/src/venus/vkr_common.h" && \
  grep -q '"VkRenderPassCreateInfo", why, why_size)' "$virgl_source/src/venus/vkr_render_pass.c" && \
  grep -q '"VkRenderPassBeginInfo"))' "$virgl_source/src/venus/vkr_render_pass.c" || \
  die "vkr_common.h, vkr_render_pass.c: a structure type twice in a chain gets past vkr (chain-repeats patch)"
# A texel view of no element, a dynamic vertex stride and blend states: what Vulkan ignores is
# taken, what the drivers read must be there (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-ignored-values.patch"
grep -q 'if (check == VKR_VIEW_EMPTY) {' "$virgl_source/src/venus/vkr_buffer.c" && \
  grep -q 'const bool count_read = !(three && (advanced || !dev->blend_coherent));' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_buffer.c, vkr_pipeline.c: Venus refuses values Vulkan ignores or passes blend states the drivers read past (ignored-values patch)"
# A draw or dispatch with a descriptor set its pipeline uses, or an index buffer, never bound
# since the begin is refused: MoltenVK reads the NULL slot when it encodes (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-unset-state.patch"
grep -q 'vkr_cmd_used_sets_ok(dispatch, st, VKR_CMD_GRAPHICS, call);' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q '!vkr_cmd_index_ok(dispatch, args->commandBuffer, "vkCmdDrawIndexed"))' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q 'vkr_pipeline_set_used_sets(init ? &arr : NULL, used);' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_command_buffer.c, vkr_pipeline.c: a draw with a set or index buffer never bound gets past vkr (unset-state patch)"
# An app's image bound to a swapchain's memory (an ALIAS_BIT image with the swapchain image's
# create info, on memory dedicated to that image) binds on MoltenVK too and holds the memory
# until its driver destroy: MoltenVK locked the freed memory at that destroy (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-alias-memory.patch"
grep -q 'vkr_image_hold_alias_memory(image, mem);' "$virgl_source/src/venus/vkr_image.c" && \
  grep -q 'vkr_device_memory_free(dev, (struct vkr_device_memory \*)obj, obj->zombie_destroy_vk);' "$virgl_source/src/venus/vkr_device.c" || \
  die "vkr_image.c, vkr_device.c: an image bound to a swapchain's memory does not hold it (alias-memory patch)"
# An image that aliases one plane of a disjoint YCbCr image (DISJOINT|ALIAS on a one-plane
# format) is asked about without DISJOINT after the driver's "no", in vkCreateImage's check and
# in the guest's format query: MoltenVK's query refuses it, its create makes it (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-disjoint-alias-format.patch"
grep -q 'q.flags = vkr_physical_device_retry_flags(info->format, info->flags, r);' "$virgl_source/src/venus/vkr_image.c" && \
  grep -q 'args->pImageFormatInfo->format, args->pImageFormatInfo->flags, args->ret);' "$virgl_source/src/venus/vkr_physical_device.c" || \
  die "vkr_image.c, vkr_physical_device.c: a one-plane DISJOINT|ALIAS image is asked about with DISJOINT (disjoint-alias-format patch)"
# Guest SPIR-V goes through SPIRV-Tools' validator after the scan, for the device's Vulkan version
# and features, after the interface locations and the type cost are checked; Function and
# Private variables are counted and Workgroup bytes checked after specialization; ray tracing
# pipelines are refused (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-spirv-validate.patch"
grep -q 'if (!vkr_spirv_valid(dev->physical_device, spirv, args->pCreateInfo->pCode,' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'vkr_spirv_interface_ok(spirv, &physical_dev->spirv_target.io, vkr_spec_lookup,' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'vkr_physical_device_init_spirv_target(physical_dev);' "$virgl_source/src/venus/vkr_physical_device.c" && \
  grep -q '"ray tracing shaders are not checked");' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_pipeline.c, vkr_physical_device.c: guest SPIR-V is not validated (spirv-validate patch)"
# A command buffer opens at most 16384 Metal passes, a MoltenVK batch 32768: Metal ended QEMU at
# about 98304 in one Metal command buffer on an M1 Max, 75000 on an M4 (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-encoder-cap.patch"
grep -q 'if (!vkr_cmd_weigh(dispatch, args->commandBuffer, weight, "vkCmdExecuteCommands"))' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q 'if (!vkr_batch_weight_ok(dispatch, queue, "vkQueueSubmit", i, submit->commandBufferCount,' "$virgl_source/src/venus/vkr_queue.c" || \
  die "vkr_command_buffer.c, vkr_queue.c: Metal passes per command buffer are not capped (encoder-cap patch)"
# Recordings and objects are charged per context and to the shared budget, the reported heaps
# are at most the apps' share, big decoder temp buffers go (#624).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-host-memory.patch"
grep -q 'if (!vkr_cmd_cost(dispatch->data, _cmd, VKR_CMD_COST_BASE, "vk" #cmd_name))' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q 'vkr_object_charge(ctx, obj); /\* OmacVM (virgl-venus-host-memory.patch) \*/' "$virgl_source/src/venus/vkr_context.h" && \
  grep -q 'vkr_memory_heaps_clamp(&physical_dev->memory_properties);' "$virgl_source/src/venus/vkr_physical_device.c" && \
  grep -q 'vkr_object_charge_more(ctx, &module->base, 2 \* (uint64_t)args->pCreateInfo->codeSize,' "$virgl_source/src/venus/vkr_pipeline.c" && \
  grep -q 'args->pCreateInfo->initialDataSize, "vkCreatePipelineCache");' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_command_buffer.c, vkr_context.h, vkr_physical_device.c, vkr_pipeline.c: recordings and objects are not charged (host-memory patch)"
# Only a primary the guest ended is submitted, and only while its secondaries are the
# recordings it executed: MoltenVK encodes a secondary's current content at the submit (or
# the primary's end with prefill), past the passes vkr weighed at the execute (#676). Ended
# is the guest's call: the guest never sees the driver's end result, and MoltenVK's fails
# for a command it could not record (it then skips the primary), which #706 refused.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-submit-state.patch"
grep -q 'if (!vkr_command_buffer_submit_ok(dispatch->data, submit->pCommandBuffers\[j\],' "$virgl_source/src/venus/vkr_queue.c" && \
  grep -q 'if (!vkr_cmd_secondaries_current(dispatch->data, cmd, "vkEndCommandBuffer"))' "$virgl_source/src/venus/vkr_command_buffer.c" && \
  grep -q 'if (!vkr_context_check(ctx, cmd->device->physical_device->limits.moltenvk, call,' "$virgl_source/src/venus/vkr_command_buffer.c" || \
  die "vkr_queue.c, vkr_command_buffer.c: a secondary recorded again or a command buffer not ended reaches the driver at the submit, or one MoltenVK could not record is refused (submit-state patch)"
# A refusal's reason is logged whole, on one line: spirv-val's message runs to about 300 characters (#710),
# and no byte below 0x20 of the reason or the guest's context name reaches it (#718).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-refusal-text.patch"
[[ $(grep -c '^   char why\[512\];$' "$virgl_source/src/venus/vkr_pipeline.c") == 3 ]] && \
  grep -q 'char why\[512\]; /\* OmacVM (virgl-venus-refusal-text.patch) \*/' "$virgl_source/src/venus/vkr_context.c" && \
  grep -qF 'refusal, one line, no control bytes' "$virgl_source/src/venus/vkr_context.c" && \
  [[ $(grep -cF 'if ((unsigned char)*c < 0x20)' "$virgl_source/src/venus/vkr_context.c") == 2 ]] && \
  grep -qxF '              name, call, why,' "$virgl_source/src/venus/vkr_context.c" || \
  die "vkr_pipeline.c, vkr_context.c: refusal reasons are cut at 192 bytes, span lines or keep control bytes (refusal-text patch)"
# Pipeline caches start empty: the guest's initial data does not reach the driver (vkr's
# checks on guest input do not cover the drivers' own cache loaders).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-cache-data.patch"
grep -q 'info.pInitialData = NULL;' "$virgl_source/src/venus/vkr_pipeline.c" || \
  die "vkr_pipeline.c: the guest's pipeline cache data reaches the driver (cache-data patch)"
# minMemoryMapAlignment as the guest's own mapping gives it (at most 4096): the guest kernel
# places every Venus mapping on a guest page, KosmicKrisp says 16384 (#786: llama.cpp).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-map-alignment.patch"
[[ $(grep -c 'minMemoryMapAlignment > VKR_GUEST_MAP_ALIGNMENT' "$virgl_source/src/venus/vkr_physical_device.c") == 2 ]] && \
  grep -qx '#define VKR_GUEST_MAP_ALIGNMENT 4096' "$virgl_source/src/venus/vkr_physical_device.c" || \
  die "vkr_physical_device.c: the guest is told the host driver's minMemoryMapAlignment (map-alignment patch)"
# A linear image with INPUT_ATTACHMENT is refused also under EXTENDED_USAGE when its format has no
# linear attachment feature: KosmicKrisp's own query says yes and Metal then ends QEMU at the bind
# (Mesa 26.3's Zink on X11).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-linear-input-attachment.patch"
[[ $(grep -c 'vkr_physical_device_linear_input_ok(' "$virgl_source/src/venus/vkr_physical_device.c") == 3 ]] && \
  grep -q 'if (!vkr_physical_device_linear_input_ok(physical_dev, info->format, info->tiling,' "$virgl_source/src/venus/vkr_image.c" || \
  die "vkr: a linear image with INPUT_ATTACHMENT is not refused (linear-input-attachment patch)"
# A device the Mac's driver lost holds new Venus devices back for a while, so a VM app that is
# started again and again after a lost device does not go straight back to the driver. Its
# rules on their own first; made against the fully patched tree, so it comes last.
"$native_dir/Tests/virgl/test-venus-restart-guard.sh"
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-device-lost-backoff.patch"
grep -q 'if (!vkr_device_restart_ok(ctx)) {' "$virgl_source/src/venus/vkr_device.c" && \
  [[ $(grep -c 'vkr_device_note_lost(' "$virgl_source/src/venus/vkr_queue.c") == 8 ]] || \
  die "vkr_device.c, vkr_queue.c: lost devices do not hold new ones back (device-lost-backoff patch)"
# The tap set capset bit 19 for its own CORE_PROFILE_ONLY; upstream's bit 19 is
# QUERY_FORMAT_MODIFIER (GBM only), and Mesa 26.3 then sent GET_PIPE_RESOURCE_LAYOUT for every
# shared texture, which this build refuses: every desktop GL context was lost. After the
# context-loss patch, whose context holds the define.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-caps-format-modifier-bit.patch"
! grep -q 'VIRGL_CAP_V2_CORE_PROFILE_ONLY' "$virgl_source/src/virgl_hw.h" "$virgl_source/src/vrend/vrend_renderer.c" && \
  ! grep -q 'QUERY_FORMAT_MODIFIER;' "$virgl_source/src/vrend/vrend_renderer.c" || \
  die "vrend_renderer.c: the guest is still told capset bit 19 (caps-format-modifier-bit patch)"
# entries are never NULL: VKR_MISSING tells a stub. Checked on the fully patched tree, after the
# last Venus patch (vkr_allocator.c keeps tables of its own, venus-protocol's loader fallbacks run
# before the stubs).
if grep -rnE --include='*.[ch]' --exclude=vkr_allocator.c --exclude-dir=venus-protocol \
     '!\(?[[:space:]]*(vk|[A-Za-z_>.-]*proc_table)[[:space:]]*(->|\.)[[:space:]]*[A-Z]|(vk|proc_table)(->|\.)[A-Z][A-Za-z0-9]*[[:space:]]*[!=]=[[:space:]]*NULL' \
     "$virgl_source/src/venus"; then
  die "src/venus: a proc table entry tested against NULL; entries are never NULL, use VKR_MISSING (missing-entries patch)"
fi
# OmacVM: 8-bit and 10-bit scanout buffers as IOSurfaces, for QEMU's direct present
# (omacvm-cocoa-present-direct.patch).
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-scanout-iosurface.patch"
# A GL texture that the guest imports into Vulkan: an IOSurface beside it that KosmicKrisp
# imports, so Chrome draws its windows and video with ANGLE on Vulkan (ADR 0084). Last: it is
# made against the tree with all the patches above.
patch -d "$virgl_source" -p1 -f -i "$native_dir/patches/virgl-venus-classic-import.patch"
[[ $(grep -c 'vrend_share_write(ctx, ' "$virgl_source/src/vrend/vrend_renderer.c") == 2 ]] && \
  grep -q '^   vrend_share_push();' "$virgl_source/src/vrend/vrend_renderer.c" && \
  grep -q 'vkr_device_memory_import_share(' "$virgl_source/src/venus/vkr_device_memory.c" || \
  die "vrend_renderer.c, vkr_device_memory.c: a GL texture is not shared with Venus (classic-import patch)"
# SPIRV-Tools' validator for Venus (virgl-venus-spirv-validate.patch): a static library with
# hidden symbols, so libvirglrenderer exports none of them (MoltenVK carries a private copy of
# its own), spirv-tools-*.patch applied; once more with AddressSanitizer for the CPU test.
spirv_tools_source="$source_parent/$spirv_tools_root_name"
for spirv_tools_patch in "$native_dir"/patches/spirv-tools-*.patch; do
  patch -d "$spirv_tools_source" -p1 -f -i "$spirv_tools_patch"
done
cmake="$tool_root/$cmake_root/CMake.app/Contents/bin/cmake"
spirv_tools_root="$dependency_root/spirv-tools"
spirv_tools_asan_root="$dependency_root/spirv-tools-asan"
build_spirv_tools() { # PREFIX CFLAGS
  local build="$source_parent/build-${1##*/}"
  "$cmake" -S "$spirv_tools_source" -B "$build" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
    -DCMAKE_C_FLAGS="$2" -DCMAKE_CXX_FLAGS="$2" \
    -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON \
    -DSPIRV-Headers_SOURCE_DIR="$source_parent/$spirv_headers_root_name" \
    -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_WERROR=OFF -DBUILD_SHARED_LIBS=OFF \
    > "$build.cmake.log" 2>&1 || { tail -20 "$build.cmake.log" >&2; die "SPIRV-Tools: cmake failed"; }
  "$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$build" SPIRV-Tools-static
  mkdir -p "$1/lib/pkgconfig" "$1/include"
  install -m 0644 "$build/source/libSPIRV-Tools.a" "$1/lib/"
  cp -R "$spirv_tools_source/include/spirv-tools" "$1/include/"
}
log "Building SPIRV-Tools 2026.3 (static, hidden symbols) for Venus' SPIR-V validation"
build_spirv_tools "$spirv_tools_root" ""
build_spirv_tools "$spirv_tools_asan_root" "-fsanitize=address -fno-omit-frame-pointer -g"
cat > "$spirv_tools_root/lib/pkgconfig/omacvm-spirv-tools.pc" <<EOF
Name: omacvm-spirv-tools
Description: SPIRV-Tools 2026.3, static with hidden symbols (OmacVM's runtime build)
Version: 2026.3
Libs: $spirv_tools_root/lib/libSPIRV-Tools.a -lc++
Cflags: -I$spirv_tools_root/include
EOF
pkg_config_libdir+=":$spirv_tools_root/lib/pkgconfig"
spirv_tools_link=("$spirv_tools_root/lib/libSPIRV-Tools.a" -lc++)
# The validator and vkr's checks on the CPU alone: every real module passes, every module that
# ended a Mac driver's process is refused, the cache and the Function element count (#624).
"$native_dir/Tests/virgl/test-venus-spirv-validate.sh" "$spirv_tools_root" "$spirv_tools_asan_root" "$virgl_source" || \
  die "the Venus SPIR-V validation test failed"

virgl_build="$virgl_source/build"
meson="$tool_root/$meson_root/meson.py"
# Optimize the graphics command path while retaining assertions and diagnostics.
log "Building optimized patched VirGL 1.3.0 for macOS $macos_deployment_target"
env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
  PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
  DYLD_LIBRARY_PATH="$private_libraries" \
  PATH="$(dirname "$ninja"):$PATH" \
  CFLAGS="-I$angle_root/include -mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
  OBJCFLAGS="-mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
  LDFLAGS="-mmacosx-version-min=$macos_deployment_target -Wl,-headerpad_max_install_names" \
  python3 "$meson" setup "$virgl_build" "$virgl_source" \
    --prefix="$virgl_root" --libdir=lib --buildtype=debugoptimized -Db_ndebug=false --wrap-mode=nodownload \
    -Ddrm-renderers=[] -Dvenus=true -Drender-server-worker=thread -Dtests=false -Dvideo=true -Dtracing=none
"$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$virgl_build"
# These test the actual shader generator and blend-state transitions, without a VM.
env DYLD_LIBRARY_PATH="$private_libraries" \
  python3 "$virgl_tap/tests/run-driver-regressions.py" \
    "$virgl_build" "$work_dir/virgl-regressions" -- \
    "-L$epoxy_root/lib" -lepoxy \
    -framework Metal -framework CoreFoundation -lobjc \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework OpenGL -framework IOSurface \
    "${spirv_tools_link[@]}" "-Wl,-rpath,$epoxy_root/lib" "-Wl,-rpath,$angle_root/lib"
# Probe real format-selection code with controlled GL availability and failures.
env DYLD_LIBRARY_PATH="$private_libraries" \
  python3 "$native_dir/Tests/virgl/run-regressions.py" \
    "$virgl_build" "$work_dir/virgl-regressions" -- \
    "-L$epoxy_root/lib" -lepoxy \
    -framework Metal -framework CoreFoundation -lobjc \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework OpenGL -framework IOSurface \
    "${spirv_tools_link[@]}" "-Wl,-rpath,$epoxy_root/lib" "-Wl,-rpath,$angle_root/lib"
python3 "$meson" install -C "$virgl_build" --no-rebuild
require_private_pkg_version virglrenderer 1.3.0
# SPIRV-Tools stays private to the renderer: no spv symbol exported, so neither its copy nor
# MoltenVK's can bind to the other's
if nm -gU "$virgl_root/lib/libvirglrenderer.1.dylib" | grep -E ' _(spv|_ZN8spvtools)'; then
  die "libvirglrenderer exports SPIRV-Tools symbols (build it with hidden visibility)"
fi

# Build against the same pinned private GLib used by QEMU; never use host libraries.
slirp_build="$source_parent/$slirp_source_root/build"
meson="$tool_root/$meson_root/meson.py"
log "Building patched libslirp 4.9.4 for macOS $macos_deployment_target"
env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
  PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
  DYLD_LIBRARY_PATH="$private_libraries" \
  PATH="$(dirname "$ninja"):$PATH" \
  CFLAGS="-mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
  LDFLAGS="-mmacosx-version-min=$macos_deployment_target -Wl,-headerpad_max_install_names" \
  python3 "$meson" setup "$slirp_build" "$source_parent/$slirp_source_root" \
    --prefix="$slirp_root" --libdir=lib --buildtype=release --wrap-mode=nodownload
"$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$slirp_build"
# The explicit build above completed the test binaries using our private Ninja.
env DYLD_LIBRARY_PATH="$slirp_build:$private_libraries" \
  python3 "$meson" test -C "$slirp_build" --no-rebuild --print-errorlogs
python3 "$meson" install -C "$slirp_build" --no-rebuild

build_dir="$source_dir/build"
mkdir "$build_dir"
log "Configuring QEMU 11.1.1 (HVF-only, Cocoa/VirGL, SLIRP, SDL audio, virtio-9p, libusb) for macOS $macos_deployment_target and newer"
(
  cd "$build_dir"
  env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
    PKG_CONFIG_PATH= \
    PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
    DYLD_LIBRARY_PATH="$private_libraries" \
    DYLD_FALLBACK_LIBRARY_PATH="$private_libraries" \
    ../configure \
      --prefix="$work_dir/install" \
      --target-list=aarch64-softmmu \
      --without-default-features \
      --enable-system \
      --enable-hvf \
      --disable-tcg \
      --enable-cocoa \
      --enable-opengl \
      --enable-virglrenderer \
      --enable-pixman \
      --enable-slirp \
      --enable-fdt=internal \
      --enable-sdl \
      --audio-drv-list=sdl \
      --enable-virtfs \
      --enable-libusb \
      --disable-debug-info \
      --disable-werror \
      --disable-download \
      --disable-containers \
      --container-command=false \
      --extra-cflags="-mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
      --extra-ldflags="-mmacosx-version-min=$macos_deployment_target" \
      --ninja="$ninja"
)

config_host="$build_dir/config-host.h"
[[ -f $config_host && ! -L $config_host ]] || die "QEMU configure did not create config-host.h"
if grep -Eq '^[[:space:]]*#define[[:space:]]+HAVE_STRCHRNUL([[:space:]]+1)?[[:space:]]*$' \
  "$config_host"; then
  die "QEMU incorrectly enabled the macOS 15.4-only strchrnul API"
fi
# qemu-darwin-surface-memory.patch acts only on macOS without a D-Bus display
# (whose client maps the surface's file): a build with one would quietly keep
# the temp files.
grep -Eq '^#define[[:space:]]+CONFIG_DARWIN([[:space:]]+1)?[[:space:]]*$' "$config_host" &&
  grep -Eq '^#undef[[:space:]]+CONFIG_DBUS_DISPLAY[[:space:]]*$' "$config_host" ||
  die "qemu-darwin-surface-memory.patch needs CONFIG_DARWIN without CONFIG_DBUS_DISPLAY (config-host.h)"
python3 - \
  "$build_dir/compile_commands.json" \
  "-mmacosx-version-min=$macos_deployment_target" \
  '-Werror=unguarded-availability-new' <<'PY'
import json
import shlex
import sys

path, deployment_flag, availability_flag = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        commands = json.load(source)
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"qemu-source-build: cannot audit compile commands: {error}")
if not isinstance(commands, list) or not commands:
    raise SystemExit("qemu-source-build: compile command database is empty")
missing = []
for record in commands:
    if not isinstance(record, dict):
        missing.append("<invalid record>")
        continue
    arguments = record.get("arguments")
    if not isinstance(arguments, list):
        command = record.get("command")
        arguments = shlex.split(command) if isinstance(command, str) else []
    if deployment_flag not in arguments or availability_flag not in arguments:
        missing.append(str(record.get("file", "<unknown source>")))
if missing:
    examples = ", ".join(missing[:5])
    raise SystemExit(
        f"qemu-source-build: compatibility flags are missing from "
        f"{len(missing)} compile commands ({examples})"
    )
print(f"[qemu-source-build] Audited compatibility flags in {len(commands)} compile commands")
PY

log "Building qemu-system-aarch64"
env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
  PKG_CONFIG_PATH= \
  PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
  DYLD_LIBRARY_PATH="$private_libraries" \
  DYLD_FALLBACK_LIBRARY_PATH="$private_libraries" \
  "$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$build_dir" qemu-system-aarch64

qemu_binary="$build_dir/qemu-system-aarch64"
description=$(file -b "$qemu_binary")
[[ $description == *Mach-O* && $description == *arm64* ]] || \
  die "source build did not produce an arm64 Mach-O QEMU binary"

# OmacVM: the UEFI firmware (edk2) and its licence notes, for booting an
# installed system through GRUB. Our own build of the edk2 QEMU ships, with
# QEMU's flags and Omarchy's boot logo (build-edk2.sh); QEMU's prebuilt one
# (TianoCore logo) with OMACVM_FIRMWARE=qemu, or when our build or its boot
# test fails. .build/firmware/firmware-source says which one it is.
firmware_dir="$native_dir/.build/firmware"
rm -rf "$firmware_dir"; mkdir -p "$firmware_dir"
install -m 0644 "$source_dir/pc-bios/edk2-licenses.txt" "$firmware_dir/edk2-licenses.txt"
firmware=${OMACVM_FIRMWARE:-omacvm}
[[ $firmware == omacvm || $firmware == qemu ]] || die "OMACVM_FIRMWARE must be omacvm or qemu"
edk2_out="$work_dir/edk2"
if [[ $firmware == omacvm ]] && ! "$native_dir/build-edk2.sh" --qemu-source "$source_dir" --out "$edk2_out"; then
  log "The edk2 build failed: using QEMU's prebuilt firmware (TianoCore logo)"
  firmware=qemu
fi

kosmickrisp_args=()
if ((with_kosmickrisp)); then
  if [[ -n ${OMACVM_KOSMICKRISP_FROM:-} ]]; then
    "$native_dir/import-kosmickrisp.sh" "$OMACVM_KOSMICKRISP_FROM"
  else
    "$native_dir/build-kosmickrisp.sh" ${archive_cache:+--archive-dir "$archive_cache"}
  fi
  kosmickrisp_args=(--source-kosmickrisp "$native_dir/.build/kosmickrisp/libvulkan_kosmickrisp.dylib")
fi

log "Relocating, capability-gating, signing, and publishing the runtime"
"$prepare_runtime" \
  --source-qemu "$qemu_binary" \
  --source-slirp "$slirp_root/lib/libslirp.0.dylib" \
  --source-virgl "$virgl_root/lib/libvirglrenderer.1.dylib" \
  ${kosmickrisp_args[@]+"${kosmickrisp_args[@]}"} \
  --archive-dir "$archive_dir"

# A stalled UDP send on the Mac must not freeze the VM, and the stall
# watchdog must name the place (an idle QEMU without guest, a few seconds).
"$native_dir/Tests/net/test-slirp-udp-stall.sh" \
  "$native_dir/.build/qemu-gpu-runtime/bin/qemu-system-aarch64" || \
  die "the slirp UDP stall test failed"

# A close() the Mac holds back (a content filter) must not freeze the VM
# either (an idle QEMU without guest, a few seconds).
"$native_dir/Tests/net/test-slirp-close-stall.sh" \
  "$native_dir/.build/qemu-gpu-runtime/bin/qemu-system-aarch64" || \
  die "the slirp close stall test failed"

# Two connections at once to a host forward (an ssh port without a window)
# must both work (an idle QEMU without guest, a few seconds).
"$native_dir/Tests/net/test-slirp-hostfwd-burst.sh" \
  "$native_dir/.build/qemu-gpu-runtime/bin/qemu-system-aarch64" || \
  die "the slirp host forward burst test failed"

# Recording from the Mac's microphone: the VM paused, a microphone that is
# gone, stops or fails, a voice that ends during a start (a made-up microphone,
# no guest system, ten seconds).
"$native_dir/Tests/audio/test-mac-mic-qemu.sh" \
  "$native_dir/.build/qemu-gpu-runtime/bin/qemu-system-aarch64" || \
  die "the microphone test failed"

# A guest's Vulkan calls never reach the Mac's driver with what Metal ends QEMU on, and what
# ended QEMU's process in vkr now ends only the app's context (ADR 0065): each case through
# vkr's own dispatch on the staged runtime's real drivers (KosmicKrisp and MoltenVK), one process
# per case; objects and binds only, nothing runs on the GPU.
python3 "$native_dir/Tests/virgl/run-venus-limits.py" \
  "$virgl_build" "$work_dir/venus-limits" "$native_dir/.build/qemu-gpu-runtime" -- \
  "-L$epoxy_root/lib" -lepoxy \
  -framework Metal -framework CoreFoundation -lobjc \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework OpenGL -framework IOSurface \
  "${spirv_tools_link[@]}" "-Wl,-rpath,$epoxy_root/lib" "-Wl,-rpath,$angle_root/lib" || \
  die "the Venus limits tests failed"

# The firmware must show the logo and name the disk's boot entry as QEMU's
# does, with the QEMU it ships with (Tests/firmware/test-firmware.py).
if [[ $firmware == omacvm ]]; then
  if python3 "$native_dir/Tests/firmware/test-firmware.py" \
      "$native_dir/.build/qemu-gpu-runtime/bin/qemu-system-aarch64" \
      "$edk2_out/edk2-aarch64-code.fd" "$edk2_out/Logo.bmp"; then
    install -m 0644 "$edk2_out/edk2-aarch64-code.fd" "$firmware_dir/"
    echo "omacvm edk2-stable202408-omacvm (Omarchy boot logo, build-edk2.sh)" > "$firmware_dir/firmware-source"
  else
    log "The edk2 build's firmware test failed: using QEMU's prebuilt firmware (TianoCore logo)"
    firmware=qemu
  fi
fi
if [[ $firmware == qemu ]]; then
  bunzip2 -c "$source_dir/pc-bios/edk2-aarch64-code.fd.bz2" > "$firmware_dir/edk2-aarch64-code.fd"
  echo "qemu edk2-stable202408-prebuilt.qemu.org (QEMU's prebuilt, TianoCore logo)" > "$firmware_dir/firmware-source"
fi
log "Firmware: $(cat "$firmware_dir/firmware-source")"

# Mark a test runtime so build-app.sh never ships it.
if [[ ${OMACVM_RUNTIME_TEST_HOOKS:-} == 1 ]]; then
  : > "$native_dir/.build/qemu-gpu-runtime.test-hooks"
else
  rm -f "$native_dir/.build/qemu-gpu-runtime.test-hooks"
fi

log "Pinned patched runtime is ready; scratch source and archives will now be removed"
