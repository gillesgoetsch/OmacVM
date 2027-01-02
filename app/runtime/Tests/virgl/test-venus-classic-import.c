/* A GL texture a Venus context imports lives twice: in vrend's 2D texture and, linear as
 * the Vulkan driver lays an image out, in an IOSurface (virgl-venus-classic-import.patch).
 * This checks the two GPU copies between them byte by byte, for each texel size and odd
 * sizes: vrend_blitter_unstride must write exactly the picture's bytes (the padding of a
 * row and what follows the picture stay) whatever state the guest left on its texture,
 * and vrend_blitter_restride must bring them back. vrend_blitter.c is compiled into this
 * test for its static functions. Then the whole path of a transfer outside a submit, through
 * the renderer's API: an upload is in the IOSurface when it returns, and a readback or a
 * partial upload takes what Venus drew just before. On the Mac's OpenGL (the GPU: Apple's
 * software renderer cannot sample an IOSurface RECTANGLE texture), no window, no Venus. */
#include "vrend/vrend_blitter.c"
#include "virglrenderer.h"
#include "virgl_hw.h"
#include "virgl_resource.h"
#define CGL_CONTEXT_RENDERER_CALLBACKS
#include "cgl-context.h"
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <IOSurface/IOSurfaceRef.h>
#include "vrend/vrend_metal.h"

#define ROW 4096u

static int failures;

static int test_make_current(virgl_gl_context ctx)
{
   return cgl_make_current(ctx) ? 0 : -1;
}

static const struct vrend_if_cbs test_cbs = { .make_current = test_make_current };

static const struct kind {
   const char *name;
   unsigned texel;
   GLenum internal, format, type;
   int mode;
} kinds[] = {
   { "B8G8R8A8", 4, GL_RGBA8, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, 0 },
   { "R8G8B8A8", 4, GL_RGBA8, GL_RGBA, GL_UNSIGNED_BYTE, 1 },
   { "R8", 1, GL_R8, GL_RED, GL_UNSIGNED_BYTE, 3 },
   { "R8G8", 2, GL_RG8, GL_RG, GL_UNSIGNED_BYTE, 4 },
   { "R16", 2, GL_R16, GL_RED, GL_UNSIGNED_SHORT, 5 },
   { "R16G16", 4, GL_RG16, GL_RG, GL_UNSIGNED_SHORT, 6 },
};

static const unsigned sizes[][2] = { { 1, 1 }, { 3, 5 }, { 255, 64 }, { 1441, 903 },
                                     { 4096, 16 }, { 5001, 37 }, { 3840, 2160 } };

static GLuint texture(const struct kind *k, unsigned w, unsigned h, const void *data)
{
   GLuint t;
   glGenTextures(1, &t);
   glBindTexture(GL_TEXTURE_2D, t);
   glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
   glTexImage2D(GL_TEXTURE_2D, 0, k->internal, w, h, 0, k->format, k->type, data);
   return t; /* bound */
}

static void round_trip(void *guest, const struct kind *k, unsigned w, unsigned h)
{
   const size_t line = (size_t)w * k->texel;
   const uint32_t stride = virgl_metal_linear_stride(w, k->texel);
   uint64_t size = (uint64_t)stride * h;
   char what[160];
   snprintf(what, sizeof(what), "%s %ux%u, %u bytes a row", k->name, w, h, stride);

   void *surface = virgl_metal_linear_iosurface_create(&size);
   uint64_t memory = 0;
   uint8_t *base = surface ? virgl_metal_iosurface_memory(surface, &memory) : NULL;
   uint8_t *picture = malloc(line * h), *back = calloc(h, line);
   if (!base || stride < line || size < (uint64_t)stride * h || !picture || !back) {
      printf("FAIL: %s: no IOSurface\n", what);
      failures++;
      return;
   }
   memset(base, 0xa5, size);
   for (size_t i = 0; i < line * h; i++)
      picture[i] = (uint8_t)(i * 31 + i / line * 7 + 3);

   GLuint rect;
   glGenTextures(1, &rect);
   glBindTexture(GL_TEXTURE_RECTANGLE, rect);
   bool ok = virgl_metal_scanout_iosurface_bind(surface, GL_RGBA8, GL_BGRA,
                                                GL_UNSIGNED_INT_8_8_8_8_REV);
   glBindTexture(GL_TEXTURE_RECTANGLE, 0);

   GLuint src = texture(k, w, h, picture);
   /* as a guest's view leaves it, with the mipmap filter a new texture has */
   static const GLint swizzle[] = { GL_ZERO, GL_ONE, GL_ALPHA, GL_RED };
   glTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_RGBA, swizzle);
   ok = ok && vrend_blitter_unstride(src, w, h, rect, ROW, stride, k->mode);
   vrend_blitter_unstride_finish(guest);
   GLint after[4];
   glBindTexture(GL_TEXTURE_2D, src);
   glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_SWIZZLE_RGBA, after);
   size_t wrong = 0, outside = 0;
   for (unsigned y = 0; y < h; y++)
      for (size_t x = 0; x < line; x++)
         wrong += base[(size_t)y * stride + x] != picture[y * line + x];
   /* a 4-byte unit that holds the last pixels of a row is written whole */
   const size_t used = (line + 3) & ~(size_t)3;
   for (uint64_t i = 0; i < size; i++)
      outside += (i / stride >= h || i % stride >= used) && base[i] != 0xa5;
   if (!ok || wrong || outside || memcmp(after, swizzle, sizeof(after))) {
      printf("FAIL: %s: to the IOSurface %s, %zu bytes wrong, %zu written outside\n", what,
             ok ? "done" : "refused", wrong, outside);
      failures++;
   }

   GLuint dst = texture(k, w, h, back);
   ok = vrend_blitter_restride(guest, dst, w, h, rect, ROW, 0, stride / 4, k->mode);
   glBindTexture(GL_TEXTURE_2D, dst);
   glPixelStorei(GL_PACK_ALIGNMENT, 1);
   glGetTexImage(GL_TEXTURE_2D, 0, k->format, k->type, back);
   if (!ok || memcmp(back, picture, line * h)) {
      printf("FAIL: %s: back into the texture\n", what);
      failures++;
   }
   glBindTexture(GL_TEXTURE_2D, 0);
   glDeleteTextures(1, &src);
   glDeleteTextures(1, &dst);
   glDeleteTextures(1, &rect);
   virgl_metal_iosurface_release(surface);
   free(picture);
   free(back);
}

/* the picture in the IOSurface against want, but for the box at 10,20 of 30x40 pixels, which
 * has the bytes of inside */
static void compare(const char *what, const uint8_t *base, uint32_t stride, const uint8_t *want,
                    const uint8_t *inside, unsigned w, unsigned h)
{
   size_t wrong = 0;
   for (unsigned y = 0; y < h; y++)
      for (unsigned x = 0; x < w; x++) {
         const bool box = inside && x >= 10 && x < 40 && y >= 20 && y < 60;
         wrong += memcmp(base + (size_t)y * stride + x * 4, (box ? inside : want) + ((size_t)y * w + x) * 4,
                         4) != 0;
      }
   if (wrong) {
      printf("FAIL: %s: %zu pixels wrong\n", what, wrong);
      failures++;
   }
}

/* as QEMU's: every context shares, the renderer's own one too */
static virgl_renderer_gl_context shared_context(void *cookie, int scanout,
                                                struct virgl_renderer_gl_ctx_param *param)
{
   (void)cookie, (void)scanout, (void)param;
   return cgl_core_context(cgl_main_ctx);
}

static int transfers(void)
{
   enum { W = 300, H = 200, SIZE = W * H * 4 };
   static int cookie;
   static uint8_t pictures[3][SIZE], back[SIZE];
   if (!cgl_init_renderer_main()) {
      printf("SKIP: no CGL core profile context\n");
      return 0;
   }
   struct virgl_renderer_resource_create_args args = {
      .handle = 1, .target = PIPE_TEXTURE_2D, .format = VIRGL_FORMAT_B8G8R8A8_UNORM,
      .bind = VIRGL_BIND_SAMPLER_VIEW | VIRGL_BIND_RENDER_TARGET, .width = W, .height = H,
      .depth = 1, .array_size = 1,
   };
   struct virgl_renderer_resource_create_args other = args;
   other.handle = 2;
   /* sub-context 1 copies resource 2 over the texture, and another one is current at the end */
   uint32_t copy[] = {
      VIRGL_CMD0(VIRGL_CCMD_CREATE_SUB_CTX, 0, 1), 1, VIRGL_CMD0(VIRGL_CCMD_SET_SUB_CTX, 0, 1), 1,
      VIRGL_CMD0(VIRGL_CCMD_RESOURCE_COPY_REGION, 0, VIRGL_CMD_RESOURCE_COPY_REGION_SIZE),
      1, 0, 0, 0, 0, 2, 0, 0, 0, 0, W, H, 1, VIRGL_CMD0(VIRGL_CCMD_SET_SUB_CTX, 0, 1), 0,
   };
   struct virgl_resource_share share;
   cgl_renderer_callbacks.create_gl_context = shared_context;
   if (virgl_renderer_init(&cookie, 0, &cgl_renderer_callbacks) ||
       virgl_renderer_context_create(1, 4, "test") || virgl_renderer_resource_create(&args, NULL, 0) ||
       virgl_renderer_resource_create(&other, NULL, 0)) {
      printf("FAIL: no renderer\n");
      return 1;
   }
   virgl_renderer_ctx_attach_resource(1, 1);
   virgl_renderer_ctx_attach_resource(1, 2);
   uint64_t memory;
   uint8_t *base = virgl_resource_share(virgl_resource_lookup(1), &share)
                      ? virgl_metal_iosurface_memory(share.iosurface, &memory) : NULL;
   if (!base) {
      printf("FAIL: the texture is not shared\n");
      return 1;
   }
   for (unsigned p = 0; p < 3; p++)
      for (size_t i = 0; i < SIZE; i++)
         pictures[p][i] = (uint8_t)(i * (31 + p * 6) + i / 1200 * 7 + p);

   struct virgl_box all = { 0, 0, 0, W, H, 1 }, box = { 10, 20, 0, 30, 40, 1 };
   struct iovec to = { back, SIZE };
   /* by vrend's own context and by a guest's, often enough to catch a copy nobody waits for */
   for (unsigned n = 0; n < 100 && !failures; n++) {
      const uint32_t ctx = n & 1;
      struct iovec from = { pictures[0], SIZE };
      virgl_renderer_transfer_write_iov(1, ctx, 0, W * 4, 0, &all, 0, &from, 1);
      compare(ctx ? "an upload of a context" : "an upload", base, share.stride, pictures[0], NULL, W, H);
      /* Venus draws twice, each picture read at once */
      for (unsigned p = 1; p < 3; p++) {
         for (unsigned y = 0; y < H; y++)
            memcpy(base + (size_t)y * share.stride, pictures[p] + y * W * 4, W * 4);
         virgl_renderer_transfer_read_iov(1, ctx, 0, W * 4, 0, &all, 0, &to, 1);
         compare(ctx ? "a readback of a context" : "a readback", back, W * 4, pictures[p], NULL, W, H);
      }
      /* and again before an upload of a part */
      for (unsigned y = 0; y < H; y++)
         memcpy(base + (size_t)y * share.stride, pictures[1] + y * W * 4, W * 4);
      virgl_renderer_transfer_write_iov(1, ctx, 0, W * 4, 0, &box, (20 * W + 10) * 4, &from, 1);
      compare(ctx ? "a part uploaded by a context" : "a part uploaded", base, share.stride, pictures[1],
              pictures[0], W, H);
      from.iov_base = pictures[1 + ctx];
      virgl_renderer_transfer_write_iov(2, 0, 0, W * 4, 0, &all, 0, &from, 1);
      if (virgl_renderer_submit_cmd(copy, 1, sizeof(copy) / 4)) {
         printf("FAIL: the submit\n");
         failures++;
      }
      compare("a submit's copy", base, share.stride, pictures[1 + ctx], NULL, W, H);
   }
   virgl_resource_share_release(&share);
   virgl_renderer_cleanup(&cookie);
   if (!failures)
      printf("PASS: transfers outside a submit see and leave Venus's picture\n");
   return failures != 0;
}

int main(int argc, char **argv)
{
   if (argc > 1)
      return transfers();

   void *main_ctx = cgl_core_context(NULL);
   void *guest = main_ctx ? cgl_core_context(main_ctx) : NULL;
   void *blitter = main_ctx ? cgl_core_context(main_ctx) : NULL;
   if (!guest || !blitter || !cgl_make_current(blitter)) {
      printf("SKIP: no CGL core profile context\n");
      return 0;
   }
   vrend_clicbs = &test_cbs;
   vrend_blit_ctx.initialised = true;
   vrend_blit_ctx.gl_context = blitter;
   blit_set_glsl_version(&vrend_blit_ctx, 410);
   glGenVertexArrays(1, &vrend_blit_ctx.vaoid);
   cgl_make_current(guest);
   for (unsigned k = 0; k < ARRAY_SIZE(kinds); k++)
      for (unsigned s = 0; s < ARRAY_SIZE(sizes); s++)
         round_trip(guest, &kinds[k], sizes[s][0], sizes[s][1]);
   if (glGetError() != GL_NO_ERROR) {
      printf("FAIL: an OpenGL error\n");
      failures++;
   }
   if (!failures)
      printf("PASS: GL textures and the memory Venus imports hold the same bytes (%zu cases)\n",
             ARRAY_SIZE(kinds) * ARRAY_SIZE(sizes));
   /* the renderer in a process of its own: this one has the blitter's state above */
   fflush(stdout);
   const pid_t pid = fork();
   if (!pid) {
      execl(argv[0], argv[0], "transfers", (char *)NULL);
      _exit(127);
   }
   int status = 1;
   waitpid(pid, &status, 0);
   return failures != 0 || status != 0;
}
