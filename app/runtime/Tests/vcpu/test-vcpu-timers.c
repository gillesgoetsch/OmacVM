/*
 * The guest's timers on time (qemu-hvf-vcpu-timers.patch, ADR 0083): the
 * patch's own function gives a thread macOS's latency tier 0 and leaves its
 * priority. The clock saver's group (ADR 0073) keeps the tier when a thread
 * joins and leaves.
 */
#include "qemu/omacvm-vcpu-clock-saver.h"
#include <mach/mach.h>
#include <mach/thread_policy.h>
#include "timers.inc"

static int failed;
#define CHECK(c, msg) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", msg); failed = 1; } } while (0)

typedef struct {
    int prio;
    integer_t tier;
} Sched;

static Sched sched_now(void)
{
    thread_latency_qos_policy_data_t lat = { 0 };
    thread_extended_info_data_t info = { 0 };
    mach_msg_type_number_t n = THREAD_LATENCY_QOS_POLICY_COUNT;
    boolean_t def = false;

    thread_policy_get(pthread_mach_thread_np(pthread_self()), THREAD_LATENCY_QOS_POLICY,
                      (thread_policy_t)&lat, &n, &def);
    n = THREAD_EXTENDED_INFO_COUNT;
    thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&info, &n);
    return (Sched) { .prio = info.pth_priority, .tier = lat.thread_latency_qos_tier };
}

static void *vcpu(void *arg)
{
    OmacvmVcs s = { .joined = false };
    Sched before = sched_now(), now;

    (void)arg;
    omacvm_vcpu_timers_on_time();
    now = sched_now();
    CHECK(before.tier != LATENCY_QOS_TIER_0, "a new thread is in latency tier 0 already: the test shows nothing");
    CHECK(now.tier == LATENCY_QOS_TIER_0, "the thread is not in latency tier 0");
    CHECK(now.prio == before.prio, "latency tier 0 changed the thread's priority");
    CHECK(omacvm_vcs_follow(&s, true), "the thread did not join the clock saver's group");
    now = sched_now();
    CHECK(now.tier == LATENCY_QOS_TIER_0 && now.prio == before.prio, "joining the clock saver's group changed the thread");
    omacvm_vcs_follow(&s, false);
    now = sched_now();
    CHECK(now.tier == LATENCY_QOS_TIER_0 && now.prio == before.prio, "leaving the clock saver's group changed the thread");
    return NULL;
}

int main(void)
{
    pthread_t t;

    pthread_create(&t, NULL, vcpu, NULL);
    pthread_join(t, NULL);
    if (!failed) {
        printf("vcpu-timers: ok\n");
    }
    return failed;
}
