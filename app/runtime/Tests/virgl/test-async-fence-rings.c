/*
 * Which fenced commands a fence report answers (qemu-virtio-gpu-async-fence-rings.patch).
 * The matching code of virtio_gpu_virgl_async_fence_bh's inner loop comes from
 * the patched hw/display/virtio-gpu-virgl.c (test-async-fence-rings.sh cuts it
 * into fence-loop.inc); here it runs over a list of commands with stand-ins.
 */
#include <stdint.h>
#include <stdio.h>

#define VIRTIO_GPU_FLAG_FENCE (1 << 0)
#define VIRTIO_GPU_FLAG_INFO_RING_IDX (1 << 1)
#define VIRTIO_GPU_RESP_OK_NODATA 0x1100

struct hdr { uint32_t flags; uint64_t fence_id; uint32_t ctx_id; uint8_t ring_idx; };
struct cmd { struct hdr cmd_hdr; int answered; };
struct fence_report { uint32_t ctx_id; uint32_t ring_idx; uint64_t fence_id; };

#define virtio_gpu_ctrl_response_nodata(g, c, r) ((void)(g), (void)(r), (c)->answered = 1)
#define QTAILQ_REMOVE(q, c, n) ((void)0)
#define g_free(c) ((void)0)

static void report(struct cmd *cmds, int n, const struct fence_report *f)
{
    void *g = NULL;
    for (int i = 0; i < n; i++) {
        struct cmd *cmd = &cmds[i];
        if (cmd->answered)
            continue;
#include "fence-loop.inc"
    }
}

static int fails;
static void expect(const char *what, int got, int want)
{
    printf("%s %s\n", got == want ? "ok  " : "FAIL", what);
    fails += got != want;
}

int main(void)
{
    /* ids count across timelines, as the guest's virtio-gpu driver gives them */
    struct cmd cmds[] = {
        { { VIRTIO_GPU_FLAG_FENCE, 10, 2, 0 }, 0 },                                  /* GL (global): an encoder frame */
        { { VIRTIO_GPU_FLAG_FENCE | VIRTIO_GPU_FLAG_INFO_RING_IDX, 11, 3, 0 }, 0 }, /* Venus ctx 3, ring 0 */
        { { VIRTIO_GPU_FLAG_FENCE | VIRTIO_GPU_FLAG_INFO_RING_IDX, 12, 4, 0 }, 0 }, /* Venus ctx 4, ring 0 */
        { { VIRTIO_GPU_FLAG_FENCE | VIRTIO_GPU_FLAG_INFO_RING_IDX, 13, 3, 1 }, 0 }, /* Venus ctx 3, ring 1 */
    };
    const int n = sizeof(cmds) / sizeof(cmds[0]);
    struct fence_report venus = { 3, 0, 11 }, venus_ctx4 = { 4, 0, 12 }, global_9 = { 0, UINT32_MAX, 9 },
                        global = { 0, UINT32_MAX, 10 }, late_ring1 = { 3, 1, 13 };

    report(cmds, n, &venus);
    expect("a Venus fence answers its own context and ring", cmds[1].answered, 1);
    expect("a Venus fence does not answer an older global (OpenGL) fence", cmds[0].answered, 0);
    expect("a Venus fence does not answer another context", cmds[2].answered, 0);
    expect("a Venus fence does not answer another ring", cmds[3].answered, 0);
    report(cmds, n, &venus_ctx4);
    expect("still not the global fence after a second Venus context", cmds[0].answered, 0);
    expect("the second context's own fence", cmds[2].answered, 1);
    report(cmds, n, &global_9);
    expect("an older global fence does not answer a newer one", cmds[0].answered, 0);
    report(cmds, n, &global);
    expect("the global fence when virglrenderer reports it", cmds[0].answered, 1);
    expect("a global fence does not answer a ring", cmds[3].answered, 0);
    report(cmds, n, &late_ring1);
    expect("ring 1 by its own fence", cmds[3].answered, 1);
    return fails ? 1 : 0;
}
