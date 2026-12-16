#!/usr/bin/env python3
"""ASan/UBSan end-to-end extracted-source tests for CMP 170HX USB4-safe gpu-unlock (r6).

Extracts real functions from the patched gpu_unlock sources (default
/usr/src/gpu-unlock-3.0.0, override with GPU_UNLOCK_SRC) and compiles the FULL
real recipes.c (real GA100 tables, Booter slots, gu_card_find and
gu_recipe_prepare) against an instrumented kernel/PCI/BAR0 mock. No root or
live module access.
"""
import os
import subprocess
import tempfile
from pathlib import Path

_env_src = Path(os.environ.get("GPU_UNLOCK_SRC", "/usr/src/gpu-unlock-3.0.0"))
SRC = _env_src / "kernel/gpu_unlock" if (_env_src / "kernel/gpu_unlock").is_dir() else _env_src

def extract(fname: str, signature: str) -> str:
    text = (SRC / fname).read_text()
    start = text.index(signature)
    brace = text.index("{", start)
    depth = 0
    for i in range(brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start:i + 1]
    raise RuntimeError(f"unterminated {signature}")

vram_add_fn = extract("vram.c", "void gu_vram_add(")

fns = "\n\n".join([
    "static void gu_fuses_capture(const struct gu_device *device, int unlock);",
    "static void gu_vram_add_counted(struct pci_dev *pdev, enum gu_vram kind);",
    "#define gu_vram_add gu_vram_add_counted",
    "void gu_vram_publish(void);",
    "static void gpu_unlock_cleanup(void);",
    "int gpu_unlock_run(const struct gu_device *device, const struct gpu_unlock_shared *shared, enum gu_unlock_mode mode);",
    "static void relink_work(void *w) { (void)w; }",
    "static void unlock_one(void *data, async_cookie_t cookie);",
    "static unsigned int gu_sleep_lock(void) { return lock_system_sleep(); }",
    "static void gu_sleep_unlock(unsigned int flags) { unlock_system_sleep(flags); }",
    "static void unlock_cards(void) { struct card *c; list_for_each_entry(c, &cards, node) { c->prepared = true; unlock_one(c, 0); } gpu_unlock_release_shared(&shared); }",
    "static void sysfs_remove_file(void *k, void *a) { (void)k; (void)a; }",
    "static int gu_pcie_p2p_check(struct pci_dev *p, void *bar, resource_size_t len) { (void)p; (void)bar; (void)len; return 0; }",
    extract("main.c", "static struct pci_dev *next_supported("),
    extract("main.c", "static bool target_card_present(void)"),
    extract("main.c", "static void unlock_one("),
    extract("main.c", "static int collect_cards("),
    extract("main.c", "static int activate_cards("),
    extract("main.c", "static int __init gpu_unlock_init("),
    extract("main.c", "static void gpu_unlock_cleanup("),
    extract("pcie.c", "bool gu_pcie_needs_flr_gate("),
    extract("unlock.c", "static int read_bar(").replace("static int read_bar(", "static int real_read_bar_impl(", 1),
    extract("unlock.c", "static void write_bar(").replace("static void write_bar(", "static void real_write_bar_impl(", 1),
    extract("unlock.c", "static bool inaccessible("),
    extract("unlock.c", "static bool quarantine_is_armed("),
    extract("unlock.c", "static int quarantine_arm("),
    extract("unlock.c", "static void quarantine_enforce("),
    extract("unlock.c", "static int quarantine_disarm("),
    extract("unlock.c", "static void usb4_quarantine_failed_unlock("),
    extract("unlock.c", "int gpu_unlock_run(").replace("int gpu_unlock_run(", "static int real_gpu_unlock_run_impl(", 1),
    r'''
int gpu_unlock_run(const struct gu_device *device, const struct gpu_unlock_shared *shared, enum gu_unlock_mode mode)
{
    g_active_work = NULL;
    int before_refs = g_module_refs;
    int before_works = g_pinned_works_len;
    int r = real_gpu_unlock_run_impl(device, shared, mode);
    if (g_module_refs == before_refs && g_pinned_works_len > before_works)
        g_pinned_works_len = before_works;
    return r;
}
''',
    extract("inforom.c", "static int read_prom("),
    vram_add_fn.replace("void gu_vram_add(", "static void real_gu_vram_add_impl(", 1),
    extract("vram.c", "void gu_vram_publish("),
    r'''
static void write_bar(struct unlock_transaction_work *work, u32 offset, u32 value)
{
    g_active_work = work;
    real_write_bar_impl(work, offset, value);
}
static int read_bar(struct unlock_transaction_work *work, u32 offset, u32 *value)
{
    g_active_work = work;
    return real_read_bar_impl(work, offset, value);
}
#undef gu_vram_add
static void gu_vram_add_counted(struct pci_dev *pdev, enum gu_vram kind)
{
    g_vram_add_calls++;
    g_vram_list_count++;
    real_gu_vram_add_impl(pdev, kind);
}
''',
])

harness = r'''
#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define __init
#define GFP_KERNEL 0
#define PCI_VENDOR_ID_NVIDIA 0x10de
#define PCI_ANY_ID (~0u)
#define PCI_VENDOR_ID_ASMEDIA 0x1b21
#define PCI_VENDOR_ID_AMD 0x1022
#define PCI_EXP_SLTCAP 0x14
#define PCI_EXP_SLTCAP_HPS 0x00000020
#define PCI_EXP_SLTCAP_HPC 0x00000040
#define PCI_COMMAND 0x04
#define PCI_COMMAND_MASTER 0x0004
#define PCI_COMMAND_MEMORY 0x0002
#define PCI_VENDOR_ID 0x00
#define GU_QUARANTINE_DRIVER "gpu_unlock_quarantined"
#define GU_OPT_UNLOCK (1u << 0)
#define GU_OPT_RESUME (1u << 1)
#define GU_OPT_RUNTIME_RESUME (1u << 2)
#define GU_OPT_VRAM_TEMPS (1u << 3)
#define GU_HBM_OFF 0
#define GU_HBM_AUTO 1
#define __maybe_unused __attribute__((unused))
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define roundup(x, y) (((x) + (y) - 1) / (y) * (y))
#define __iomem
#define resource_size_t unsigned long long
#include "recipes.h"
#include "registers.h"
#define IORESOURCE_MEM 0x00000200
#define IORESOURCE_UNSET 0x00002000
#define IORESOURCE_DISABLED 0x00001000
#define ENOMEM 12
#define EIO 5
#define EBUSY 16
#define ENODEV 19
#define EOPNOTSUPP 95
#define EBADMSG 74
#define ETIMEDOUT 110
#define EINVAL 22
#define ERANGE 34
#define INIT_DELAYED_WORK(w, fn) do { (void)(w); (void)(fn); } while (0)
#define PROM_SIZE 0x100000u
#define PROM_PAGE_SIZE 4096u
#define IS_ERR(p) ((uintptr_t)(p) > (uintptr_t)-4096)
#define PTR_ERR(p) ((int)(uintptr_t)(p))
#define ERR_PTR(e) ((void *)(uintptr_t)(-(e)))
#define READ_ONCE(x) (x)
#define WRITE_ONCE(x, v) do { (x) = (v); } while (0)
#define async_cookie_t unsigned int
#define dev_err(dev, fmt, ...) do {} while (0)
#define dev_crit(dev, fmt, ...) do {} while (0)
#define dev_dbg(dev, fmt, ...) do {} while (0)
#define dev_info(dev, fmt, ...) do { if (strstr(fmt, "stage=handoff")) printf("  [handoff] " fmt, ##__VA_ARGS__); } while (0)
#define pci_err(pdev, fmt, ...) do {} while (0)
#define pci_warn(pdev, fmt, ...) do {} while (0)
#define pci_info(pdev, fmt, ...) do {} while (0)
#define pr_info(fmt, ...) do {} while (0)
#define pr_warn(fmt, ...) do {} while (0)
#define pr_err(fmt, ...) printf("  [pr_err] " fmt, ##__VA_ARGS__)

typedef struct { int dummy; } spinlock_t;
#define guard(type) for (int _once = 1; _once; _once = 0) if (0) {} else (void)
#define pci_is_root_bus(pbus) (!(pbus)->parent)
#define pci_dev_lock(p) do {} while (0)
#define pci_dev_unlock(p) do {} while (0)
#define lock_system_sleep() 0u
#define unlock_system_sleep(f) do { (void)(f); } while (0)
#define usleep_range(a, b) do {} while (0)

struct pci_bus { struct pci_bus *parent; struct pci_dev *self; };
struct resource { unsigned long flags; unsigned long long start, end; void *parent; };
struct device { struct { const char *name; spinlock_t lock; } driver_override; };
struct pci_dev {
    unsigned int vendor, device;
    void *driver;
    int is_thunderbolt, is_pcie, is_hotplug_bridge;
    int master;
    u16 cmd_reg;
    u32 sltcap;
    int cap_read_fails;
    struct pci_dev *upstream;
    struct pci_bus *bus;
    struct device dev;
    struct resource resource[6];
    char pci_name[32];
    unsigned char bar_mem[0x1000000];
    u32 rom_page_reg;
    int refs, alive, get_count, put_count;
    int idx;
};

struct gu_hbm_policy { int mode; };
struct gu_options { unsigned int enabled; struct gu_hbm_policy hbm; };
struct gu_device { struct pci_dev *pdev; const struct gu_card *recipe; };
struct gpu_unlock_shared { void *loader; };
static struct gpu_unlock_shared shared = { .loader = (void *)0x1 }, runtime_shared = { .loader = (void *)0x1 };
static void gpu_unlock_release_shared(void *s);
struct gpu_unlock_firmware { int prepared, error; };
struct gpu_unlock_booter { const void *fw; };
enum gu_unlock_mode { GU_UNLOCK_BOOT, GU_UNLOCK_RESUME, GU_UNLOCK_RUNTIME_RESUME };

enum gu_lifecycle { GU_ALLOCATED, GU_PUBLISHED, GU_ACTIVE, GU_STOCK, GU_QUIESCED };
struct unlock_transaction_work {
    struct pci_dev *pdev;
    const struct gu_card *card;
    const void *bundle, *booter, *loader_fw;
    const struct gu_payload *payload;
    bool resume;
    int state;
    void *bar;
    resource_size_t bar_len;
    u16 original_cmd;
    bool cmd_valid, enabled, region, master;
    bool ecc_enabled;
    struct gu_reg_write *prepared_writes;
    struct gu_write_table privileged;
    bool firmware_started, retained, quarantine_owned;
    bool card_write_done, handover_clean, overrides_captured, direct_flr_verified;
    bool pci_save_attempted;
    void *previous_pci_state;
    bool error_reported;
    u32 pages_allocated, page_count;
    u32 last_offset, last_value;
    bool last_valid;
};

struct list_head { struct list_head *next, *prev; };
#define LIST_HEAD(name) struct list_head name = { &name, &name }
#define list_empty(h) ((h)->next == (h))
#define list_add_tail(n, h) do { (n)->next = (h); (n)->prev = (h)->prev; (h)->prev->next = (n); (h)->prev = (n); } while (0)
#define list_del(n) do { (n)->prev->next = (n)->next; (n)->next->prev = (n)->prev; } while (0)
#define list_for_each_entry(pos, head, member) \
    for (pos = (head)->next == (head) ? NULL : (typeof(pos))((char *)(head)->next - offsetof(typeof(*pos), member)); \
         pos != NULL; \
         pos = (pos->member.next == (head)) ? NULL : (typeof(pos))((char *)pos->member.next - offsetof(typeof(*pos), member)))
#define list_for_each_entry_safe(pos, n, head, member) \
    for (pos = (head)->next == (head) ? NULL : (typeof(pos))((char *)(head)->next - offsetof(typeof(*pos), member)), \
         n = pos ? ((pos->member.next == (head)) ? NULL : (typeof(pos))((char *)pos->member.next - offsetof(typeof(*pos), member))) : NULL; \
         pos != NULL; \
         pos = n, n = pos ? ((pos->member.next == (head)) ? NULL : (typeof(pos))((char *)pos->member.next - offsetof(typeof(*pos), member))) : NULL)

struct card {
    struct list_head node;
    struct gu_device device;
    struct gu_options options;
    bool unlocked, attempted, prepared;
    int unlock_error;
    void *hbm, *pm, *runtime_pm;
    int relink;
};
static LIST_HEAD(cards);

struct vram { struct list_head node; struct pci_dev *pdev; enum gu_vram kind; };
static LIST_HEAD(vrams);

static size_t g_last_prepared_count, g_last_launch_start, g_last_launch_count;
static int g_boot_launches;
static u32 g_launch_addrs[GU_PAYLOAD_MAX_WRITES], g_launch_vals[GU_PAYLOAD_MAX_WRITES];

static bool g_gu_config_unlock_any = true;
static unsigned int card_wait_ms = 15000;
static bool resume = true, pm_suspending, pm_registered, relink_published;
static bool gu_usb4_quarantined;
static unsigned int gu_retained_cards, gu_quarantined_cards;
static struct { struct { int kobj; } mkobj; } g_this_module;
#define THIS_MODULE (&g_this_module)

static int g_module_refs, g_writel_calls, g_inforom_paged_writes, g_inforom_marked_before_write;
static int g_vram_add_calls, g_vram_scheduled_work, g_vram_fbpa_maps, g_vram_list_count;
static int g_fuses_capture_calls, g_fuses_bar0_writes, g_fuses_snapshots;
static int g_hbm_starts, g_pm_adds, g_relink_queues;
static int g_inject_preflight_fail, g_inject_inforom_fail, g_inject_preos_write_fail;
static int g_inject_fwsec_fail, g_inject_handover_late_fail, g_inject_capture_fail;
static int g_inject_unwind_err, g_inject_ecc_enabled;
static int g_card_fail_idx = -1;

static struct unlock_transaction_work *g_active_work;
static struct pci_dev *g_current_bar_pdev;
static struct pci_dev *g_bus[4];
static int g_bus_len;
static int poll_work;
static struct { int dummy; } pm_nb;
static struct { int attr; } relink_attr;
static const char *const gu_hbm_mode_names[2] = { "off", "auto" };

static void *g_pinned_works[16];
static int g_pinned_works_len;
static void *kzalloc(size_t n, int flags)
{
    (void)flags;
    void *p = calloc(1, n);
    if (p && n == sizeof(struct unlock_transaction_work) && g_pinned_works_len < 16)
        g_pinned_works[g_pinned_works_len++] = p;
    return p;
}
static void *kcalloc(size_t n, size_t size, int flags)
{
    (void)flags;
    return calloc(n, size);
}
static void kfree(void *p) { free(p); }
static void kvfree(void *p) { free(p); }

/* Compile the COMPLETE real recipes.c: real GA100/GA10x/TU102/AD10x tables,
 * ga100_payload + ga100_slots (6 writes/launch), gu_card_find(), and
 * gu_recipe_prepare() (including the r6 prefix roundup alignment). Its static
 * cards[] table is renamed only in this TU to avoid colliding with main.c's
 * LIST_HEAD(cards); no table entry or logic is modified. */
#define cards gu_recipe_cards
#include "recipes.c"
#undef cards

static void pci_dev_put(struct pci_dev *pdev);
static void write_bar(struct unlock_transaction_work *work, u32 offset, u32 value);
static int read_bar(struct unlock_transaction_work *work, u32 offset, u32 *value);
static void real_gu_vram_add_impl(struct pci_dev *pdev, enum gu_vram kind);
static int read_prom(void *bar, resource_size_t len, u32 offset, u32 size, u32 window, u8 *image);

static struct pci_dev *container_of_bar(void *addr) { (void)addr; return g_current_bar_pdev; }
static u32 mock_bar_read(struct pci_dev *pdev, u32 offset)
{
    if (offset == GU_PMC_BOOT_0_OFFSET)
        return (g_active_work && g_active_work->card) ? (u32)(g_active_work->card->chip << 20) : 0x17000000u;
    if (offset == GU_ROM_ADDR_OFFSET_2) return pdev->rom_page_reg;
    if (offset >= GU_PROM_DATA_OFFSET && offset < GU_PROM_DATA_OFFSET + 0x10000u) return 0x004a4646u;
    if (offset >= GU_PROM_2_DATA_OFFSET && offset < GU_PROM_2_DATA_OFFSET + 0x10000u) return 0x004a4646u;
    return 0x0u;
}
static void mock_bar_write(struct unlock_transaction_work *work, u32 offset, u32 value)
{
    g_writel_calls++;
    if (offset == GU_ROM_ADDR_OFFSET_2) {
        g_inforom_paged_writes++;
        if (work->card_write_done) g_inforom_marked_before_write++;
        work->pdev->rom_page_reg = value;
    }
}
#define readl(addr) mock_bar_read(g_active_work->pdev, (u32)((uintptr_t)(addr) - (uintptr_t)g_active_work->bar))
static void writel(u32 val, void *addr)
{
    mock_bar_write(g_active_work, (u32)((uintptr_t)(addr) - (uintptr_t)g_active_work->bar), val);
}

static struct pci_dev *pci_get_device(unsigned int v, unsigned int id, struct pci_dev *from)
{
    int start = 0; (void)v; (void)id;
    if (from) {
        assert(from->alive && from->refs > 0);
        from->refs--; from->put_count++;
        for (int i = 0; i < g_bus_len; i++) if (g_bus[i] == from) { start = i + 1; break; }
    }
    for (int i = start; i < g_bus_len; i++) { g_bus[i]->refs++; g_bus[i]->get_count++; return g_bus[i]; }
    return NULL;
}
static void pci_dev_put(struct pci_dev *pdev)
{
    assert(pdev->alive && pdev->refs > 0);
    pdev->refs--; pdev->put_count++;
}
static struct pci_dev *pci_dev_get(struct pci_dev *pdev)
{
    assert(pdev->alive);
    pdev->refs++; pdev->get_count++;
    return pdev;
}
static void drop_card(struct card *c)
{
    list_del(&c->node);
    pci_dev_put(c->device.pdev);
    free(c);
}
static void schedule_delayed_work(int *w, unsigned long delay)
{
    (void)w; (void)delay;
    if (!list_empty(&vrams)) {
        g_vram_scheduled_work++;
        g_vram_fbpa_maps += g_vram_list_count;
    }
}
static void cancel_delayed_work_sync(int *w) { (void)w; }
static void gu_vram_remove(void)
{
    struct vram *v, *next;
    cancel_delayed_work_sync(&poll_work);
    list_for_each_entry_safe(v, next, &vrams, node) {
        list_del(&v->node);
        pci_dev_put(v->pdev);
        free(v);
        g_vram_list_count--;
    }
}
static void gu_fuses_capture(const struct gu_device *device, int unlock)
{
    (void)device; (void)unlock;
    g_fuses_capture_calls++;
    g_fuses_bar0_writes += 2;
    g_fuses_snapshots++;
}
static void gu_fuses_publish(void) {}
static void gu_fuses_remove(void) { g_fuses_snapshots = 0; }
static void gu_hbm_remove(void *h) { (void)h; }
static void gu_runtime_pm_remove(void *p) { (void)p; }
static void gu_pm_remove(void *p) { (void)p; }
static void gu_overrides_remove(void) {}
static int gu_overrides_publish(void) { return 0; }
static void restart_relink(void) { g_relink_queues++; }
static void publish_relink(void) {}
static void *gu_hbm_start(struct pci_dev *p, struct gu_hbm_policy *pol) { (void)p; (void)pol; g_hbm_starts++; return (void *)0x1; }
static void *gu_pm_add(void *d, void *fn, void *c) { (void)d; (void)fn; (void)c; g_pm_adds++; return (void *)0x1; }
static void *gu_runtime_pm_add(struct pci_dev *p, void *fn, void *c) { (void)p; (void)fn; (void)c; g_pm_adds++; return (void *)0x1; }
static int unlock_again(void *c) { (void)c; return 0; }
static int unlock_runtime(void *c) { (void)c; return 0; }
static int register_pm_notifier(void *nb) { (void)nb; return 0; }
static int unregister_pm_notifier(void *nb) { (void)nb; return 0; }
static struct gu_options gu_config_resolve(const char *name)
{
    struct gu_options o = { .enabled = GU_OPT_UNLOCK | GU_OPT_RESUME | GU_OPT_VRAM_TEMPS, .hbm = { .mode = GU_HBM_AUTO } };
    (void)name;
    return o;
}
static int gu_config_init(void) { return 0; }
static bool gu_config_unlock_any(void) { return g_gu_config_unlock_any; }
static void gu_config_report_unmatched(void) {}
static char *pci_name(struct pci_dev *pdev) { return pdev->pci_name; }
static unsigned long long pci_resource_start(struct pci_dev *pdev, int bar) { return pdev->resource[bar].start; }
static unsigned long long pci_resource_len(struct pci_dev *pdev, int bar) { return pdev->resource[bar].end - pdev->resource[bar].start + 1; }
static struct pci_dev *pci_upstream_bridge(struct pci_dev *pdev) { return pdev->upstream; }
static int pci_is_thunderbolt_attached(struct pci_dev *pdev)
{
    struct pci_dev *p = pdev;
    if (pdev->is_thunderbolt) return 1;
    while ((p = p->upstream)) if (p->is_thunderbolt) return 1;
    return 0;
}
static int pci_is_pcie(struct pci_dev *pdev) { return pdev->is_pcie; }
static int pcie_capability_read_dword(struct pci_dev *pdev, int pos, u32 *val)
{
    (void)pos;
    if (pdev->cap_read_fails) return -EIO;
    *val = pdev->sltcap;
    return 0;
}
static int device_has_driver_override(struct device *dev) { return dev->driver_override.name != NULL; }
static int device_set_driver_override(struct device *dev, const char *s)
{
    if (s && *s) { dev->driver_override.name = GU_QUARANTINE_DRIVER; return 0; }
    dev->driver_override.name = NULL;
    return 0;
}
static void pci_clear_master(struct pci_dev *pdev) { pdev->master = 0; pdev->cmd_reg &= ~PCI_COMMAND_MASTER; }
static int pci_read_config_word(struct pci_dev *pdev, int pos, u16 *val) { (void)pos; *val = pdev->cmd_reg; return 0; }
static int pci_read_config_dword(struct pci_dev *pdev, int pos, u32 *val) { (void)pos; *val = 0x10de2082u; return 0; }
static void __module_get(void *m) { (void)m; g_module_refs++; }

static int unlock_transaction_result(struct unlock_transaction_work *w, int err, const char *fn, int line)
{
    (void)fn; (void)line;
    if (err && !w->error_reported) w->error_reported = true;
    return err;
}
#define GU_RESULT(r) unlock_transaction_result(work, (r), __func__, __LINE__)

static int check_devres_empty(struct unlock_transaction_work *work, const char *p) { (void)work; (void)p; return 0; }
static int unlock_transaction_claim(struct unlock_transaction_work *work)
{
    work->cmd_valid = true;
    work->original_cmd = work->pdev->cmd_reg & ~PCI_COMMAND_MASTER;
    work->pdev->cmd_reg = work->original_cmd;
    work->region = true; work->enabled = true;
    work->bar = work->pdev->bar_mem; work->bar_len = sizeof(work->pdev->bar_mem);
    g_current_bar_pdev = work->pdev;
    return 0;
}
static int usb4_preflight_gate(struct unlock_transaction_work *work)
{
    if (g_inject_preflight_fail && work->pdev->idx == g_card_fail_idx) return GU_RESULT(-EOPNOTSUPP);
    return 0;
}
static int unlock_transaction_layout(struct unlock_transaction_work *work) { (void)work; return 0; }
static int unlock_transaction_dma(struct unlock_transaction_work *work) { (void)work; return 0; }
static int unlock_transaction_gfw(struct unlock_transaction_work *work) { (void)work; return 0; }
static int unlock_transaction_preos(struct unlock_transaction_work *work)
{
    if (g_inject_preos_write_fail && work->pdev->idx == g_card_fail_idx) {
        work->card_write_done = true;
        write_bar(work, 0x200u, 0x1u);
        return GU_RESULT(-ETIMEDOUT);
    }
    return 0;
}
static int gu_inforom_read(struct device *dev, void *bar, resource_size_t len, u32 carveout, const char name[3], u8 *obj, size_t obj_size)
{
    (void)dev; (void)bar; (void)len; (void)carveout; (void)name; (void)obj; (void)obj_size;
    struct unlock_transaction_work *work = g_active_work;
    u8 img[16];
    u32 prom_off = (work->card && work->card->chip >= 0x172) ? PROM_SIZE : 0u;
    int r = read_prom(work->bar, work->bar_len, prom_off, 16, 0, img);
    if (r) return r;
    if (g_inject_inforom_fail && work->pdev->idx == g_card_fail_idx) return -EBADMSG;
    return 0;
}
static int gu_ecc_read_mode(struct device *dev, void *bar, resource_size_t len, const struct gu_ecc_recipe *r, bool *enabled)
{
    (void)r; (void)dev;
    *enabled = g_inject_ecc_enabled ? true : false;
    return gu_inforom_read(dev, bar, len, 0x100000u, "EEN", NULL, 0);
}
static int unlock_transaction_fwsec(struct unlock_transaction_work *work)
{
    if (g_inject_fwsec_fail && work->pdev->idx == g_card_fail_idx) return GU_RESULT(-EIO);
    work->card_write_done = true;
    work->firmware_started = true;
    return 0;
}
static int publish_signature(struct unlock_transaction_work *work) { work->state = GU_PUBLISHED; return 0; }
/* Mirrors unlock.c run_privileged_writes() slot batching against the REAL
 * payload->writes and records every launch frame for R6 recipe assertions. */
static int run_privileged_writes(struct unlock_transaction_work *work, const struct gu_write_table *t)
{
    const size_t per_launch = work->payload->writes - 1;
    struct gu_reg_write batch[GU_PAYLOAD_MAX_WRITES];
    size_t i, j, count;
    if (!t->count) return 0;
    if (work->payload->writes < 2 || work->payload->writes > GU_PAYLOAD_MAX_WRITES)
        return GU_RESULT(-EINVAL);
    work->state = GU_ACTIVE;
    g_last_prepared_count = t->count;
    for (i = 0; i < t->count; i += per_launch) {
        count = t->count - i;
        if (count > per_launch) count = per_launch;
        for (j = 0; j < per_launch; j++)
            batch[j] = j < count ? t->entries[i + j] : batch[count - 1];
        batch[per_launch] = (struct gu_reg_write)GU_WRITE(GU_WPR2_ADDR_HI_OFFSET, 0);
        g_boot_launches++;
        g_last_launch_start = i;
        g_last_launch_count = count;
        for (j = 0; j <= per_launch; j++) {
            g_launch_addrs[j] = batch[j].addr;
            g_launch_vals[j] = batch[j].value;
            write_bar(work, batch[j].addr, batch[j].value);
        }
    }
    return 0;
}
static int restore_stock_signature(struct unlock_transaction_work *work) { work->state = GU_STOCK; return 0; }
static int unlock_transaction_handover(struct unlock_transaction_work *work)
{
    work->state = GU_QUIESCED;
    work->card_write_done = true;
    write_bar(work, 0x400u, 0x1u);
    if (g_inject_handover_late_fail && work->pdev->idx == g_card_fail_idx)
        return GU_RESULT(-EIO);
    work->handover_clean = true;
    return 0;
}
static int gu_overrides_capture(const struct gu_device *d)
{
    if (g_inject_capture_fail && d->pdev->idx == g_card_fail_idx) return -EIO;
    return 0;
}
static int unlock_transaction_flr(struct unlock_transaction_work *work)
{
    work->state = GU_QUIESCED;
    return 0;
}
static int unlock_transaction_unwind(struct unlock_transaction_work *work)
{
    if (work->firmware_started && work->state != GU_QUIESCED) {
        work->retained = true;
        pci_clear_master(work->pdev);
        work->master = false;
        return GU_RESULT(-EBUSY);
    }
    if (g_inject_unwind_err && work->pdev->idx == g_card_fail_idx) return GU_RESULT(-EIO);
    pci_clear_master(work->pdev);
    work->master = false;
    work->bar = NULL; work->region = false; work->enabled = false;
    return 0;
}
static int unlock_transaction_suspended(struct unlock_transaction_work *work, bool rt) { (void)work; (void)rt; return 0; }
static void gpu_unlock_release_shared(void *s) { (void)s; }
int gu_payload_check(const struct gu_payload *p) { (void)p; return 0; }
static const void *gpu_unlock_bundle_find(const struct gpu_unlock_shared *s, const void *f)
{
    (void)s; (void)f;
    static struct gpu_unlock_firmware b = { .prepared = 1, .error = 0 };
    return &b;
}
static const void *gpu_unlock_booter_find(const struct gpu_unlock_shared *s, const void *b)
{
    (void)s; (void)b;
    static struct gpu_unlock_booter bt = { .fw = (const void *)0x1 };
    return &bt;
}
static int pci_load_and_free_saved_state(struct pci_dev *p, void **st) { (void)p; (void)st; return 0; }
static void pci_load_saved_state(struct pci_dev *p, void *st) { (void)p; (void)st; }
'''

tail = r'''
static void reset_harness(int ncards)
{
    int pin_per_card = (gu_retained_cards + gu_quarantined_cards) ? 1 : 0;
    for (int i = 0; i < g_bus_len; i++) {
        struct pci_dev *p = g_bus[i];
        int exp_refs = (p->dev.driver_override.name && pin_per_card) ? pin_per_card : 0;
        assert(p->refs == exp_refs);
        while (p->refs > 0) pci_dev_put(p);
        free(p->bus->parent->parent);
        free(p->bus->parent);
        free(p->bus);
        free(p->upstream->upstream);
        free(p->upstream);
        free(p);
        g_bus[i] = NULL;
    }
    while (!list_empty(&cards)) { struct card *c = (struct card *)cards.next; drop_card(c); }
    gu_vram_remove();
    g_bus_len = ncards;
    for (int i = 0; i < ncards; i++) {
        struct pci_dev *p = calloc(1, sizeof(*p));
        assert(p);
        p->alive = 1; p->vendor = PCI_VENDOR_ID_NVIDIA; p->device = 0x2082; p->is_pcie = 1;
        p->idx = i; p->master = 1; p->cmd_reg = PCI_COMMAND_MASTER | PCI_COMMAND_MEMORY;
        p->resource[0].flags = IORESOURCE_MEM; p->resource[0].start = 0xa4000000;
        p->resource[0].end = 0xa4000000 + 16 * 1024 * 1024 - 1; p->resource[0].parent = p;
        snprintf(p->pci_name, sizeof(p->pci_name), "0000:63:00.%d", i);
        struct pci_bus *rb = calloc(1, sizeof(*rb)), *sb = calloc(1, sizeof(*sb)), *tb = calloc(1, sizeof(*tb));
        struct pci_dev *rp = calloc(1, sizeof(*rp)), *sw = calloc(1, sizeof(*sw));
        sb->parent = rb; sb->self = rp; tb->parent = sb; tb->self = sw;
        rp->is_pcie = 1; rp->vendor = PCI_VENDOR_ID_AMD; rp->device = 0x150a; rp->bus = rb;
        sw->is_pcie = 1; sw->vendor = PCI_VENDOR_ID_ASMEDIA; sw->device = 0x2461; sw->bus = sb; sw->upstream = rp;
        p->bus = tb; p->upstream = sw;
        g_bus[i] = p;
    }
    gu_usb4_quarantined = false; gu_retained_cards = 0; gu_quarantined_cards = 0;
    g_module_refs = 0; g_writel_calls = 0; g_inforom_paged_writes = 0; g_inforom_marked_before_write = 0;
    g_vram_add_calls = 0; g_vram_scheduled_work = 0; g_vram_fbpa_maps = 0; g_vram_list_count = 0;
    g_fuses_capture_calls = 0; g_fuses_bar0_writes = 0; g_fuses_snapshots = 0;
    g_hbm_starts = 0; g_pm_adds = 0; g_relink_queues = 0;
    g_inject_preflight_fail = g_inject_inforom_fail = g_inject_preos_write_fail = 0;
    g_inject_fwsec_fail = g_inject_handover_late_fail = g_inject_capture_fail = 0;
    g_inject_unwind_err = 0;
    g_inject_ecc_enabled = 0;
    g_card_fail_idx = -1;
    g_boot_launches = 0; g_last_prepared_count = 0;
    g_last_launch_start = 0; g_last_launch_count = 0;
}
static void free_harness(void)
{
    while (!list_empty(&cards)) { struct card *c = (struct card *)cards.next; drop_card(c); }
    gu_vram_remove();
    reset_harness(0);
    for (int i = 0; i < g_pinned_works_len; i++) {
        struct unlock_transaction_work *pw = g_pinned_works[i];
        free(pw->prepared_writes);
        free(pw);
    }
    g_pinned_works_len = 0;
}
static bool bind_refused(struct pci_dev *p, const char *drv)
{
    return p->dev.driver_override.name && strcmp(p->dev.driver_override.name, drv) != 0;
}
static void assert_quarantine_only(int nfailed)
{
    assert(g_module_refs == nfailed);
    assert((gu_retained_cards + gu_quarantined_cards) == (unsigned int)nfailed);
    assert(gu_usb4_quarantined);
    for (int i = 0; i < g_bus_len; i++) {
        assert(g_bus[i]->master == 0 && !(g_bus[i]->cmd_reg & PCI_COMMAND_MASTER));
        assert(bind_refused(g_bus[i], "nvidia") && bind_refused(g_bus[i], "nouveau"));
    }
    assert(g_vram_add_calls == 0 && list_empty(&vrams));
    assert(g_vram_scheduled_work == 0 && g_vram_fbpa_maps == 0);
    assert(g_hbm_starts == 0 && g_pm_adds == 0 && g_relink_queues == 0);
    assert(g_fuses_capture_calls == 0 && g_fuses_bar0_writes == 0 && g_fuses_snapshots == 0);
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("=== R5-T1: refcount regression (target_card_present) ===\n");
    reset_harness(3);
    assert(target_card_present());
    for (int i = 0; i < 3; i++) assert(g_bus[i]->refs == 0);
    free_harness();
    printf("R5-T1 PASS\n");

    printf("=== R5-T2: strict fail-closed gu_pcie_needs_flr_gate() regression ===\n");
    {
        static struct pci_bus root_bus, sec_bus;
        static struct pci_dev rp, sw, ep;
        memset(&root_bus, 0, sizeof(root_bus));
        memset(&sec_bus, 0, sizeof(sec_bus));
        memset(&rp, 0, sizeof(rp));
        memset(&sw, 0, sizeof(sw));
        memset(&ep, 0, sizeof(ep));
        sec_bus.parent = &root_bus; sec_bus.self = &sw;
        rp.is_pcie = 1; rp.vendor = PCI_VENDOR_ID_AMD; rp.device = 0x150a; rp.bus = &root_bus;
        sw.is_pcie = 1; sw.vendor = PCI_VENDOR_ID_ASMEDIA; sw.device = 0x2461; sw.bus = &sec_bus; sw.upstream = &rp;
        ep.is_pcie = 1; ep.upstream = &sw;
        assert(gu_pcie_needs_flr_gate(&ep) == true);
        ep.upstream = &rp;
        assert(gu_pcie_needs_flr_gate(&ep) == true);
        rp.device = 0x14db;
        assert(gu_pcie_needs_flr_gate(&ep) == false);
        rp.cap_read_fails = 1;
        assert(gu_pcie_needs_flr_gate(&ep) == true);
        rp.cap_read_fails = 0; rp.is_pcie = 0;
        assert(gu_pcie_needs_flr_gate(&ep) == true);
        rp.is_pcie = 1; ep.upstream = NULL;
        assert(gu_pcie_needs_flr_gate(&ep) == true);
    }
    printf("R5-T2 PASS: direct root=false; SLTCAP fail/non-PCIe/no-bridge/ASMedia/AMD-USB4=true\n");

    printf("=== R5-E2E-1: gpu_unlock_init() quarantine-only all-fail via REAL paged InfoROM write (GA102 0x2200) + ECC fail ===\n");
    reset_harness(1);
    g_bus[0]->device = 0x2200; /* Real GA102 (chip=0x172) exercises paged read_prom() writes */
    g_card_fail_idx = 0; g_inject_inforom_fail = 1;
    int rc = gpu_unlock_init();
    assert(rc == 0);
    assert(g_inforom_paged_writes == 2 && g_inforom_marked_before_write == g_inforom_paged_writes);
    assert(gu_quarantined_cards == 1 && gu_retained_cards == 0);
    assert_quarantine_only(1);
    printf("R5-E2E-1 PASS: init rc=%d paged_writes=%d marked_before=%d vram_work=%d fbpa_map=%d hbm=%d pm=%d relink=%d fuses=%d/%d module_refs=%d override=quarantined bme_off=1 bind_refused=1\n",
           rc, g_inforom_paged_writes, g_inforom_marked_before_write, g_vram_scheduled_work, g_vram_fbpa_maps,
           g_hbm_starts, g_pm_adds, g_relink_queues, g_fuses_capture_calls, g_fuses_bar0_writes, g_module_refs);
    free_harness();

    printf("=== R5-E2E-1b: GA100 0x2082 ECC read failure -> quarantined & pinned, zero vram/fuses ===\n");
    reset_harness(1);
    g_card_fail_idx = 0; g_inject_inforom_fail = 1;
    rc = gpu_unlock_init();
    assert(rc == 0 && gu_quarantined_cards == 1 && gu_retained_cards == 0);
    assert_quarantine_only(1);
    printf("R5-E2E-1b PASS: GA100 0x2082 ECC failure quarantined+pinned, vram=0 fuses=0 hbm=0 pm=0\n");
    free_harness();

    printf("=== R5-E2E-2: mixed success (card 0 GA100 0x2082) + quarantine-pinned paged InfoROM failure (card 1 GA102 0x2200) ===\n");
    reset_harness(2);
    g_bus[1]->device = 0x2200;
    g_card_fail_idx = 1; g_inject_inforom_fail = 1;
    rc = gpu_unlock_init();
    assert(rc == 0);
    assert(g_inforom_paged_writes == 2 && g_inforom_marked_before_write == 2);
    assert(!bind_refused(g_bus[0], "nvidia"));
    assert(bind_refused(g_bus[1], "nvidia") && bind_refused(g_bus[1], "nouveau"));
    assert(g_bus[1]->master == 0);
    assert(g_vram_add_calls == 1 && g_vram_list_count == 1 && g_vram_scheduled_work == 1);
    assert(g_fuses_capture_calls == 1 && g_fuses_bar0_writes == 2 && g_fuses_snapshots == 1);
    assert(g_hbm_starts == 1 && g_pm_adds == 1 && g_relink_queues == 1);
    assert(gu_quarantined_cards == 1 && g_module_refs == 1);
    printf("R5-E2E-2 PASS: only unlocked card0 got vram=1/fuses=1/hbm=1/pm=1; failed card1 vram=0/fuses=0 quarantined+pinned\n");
    free_harness();

    printf("=== R5-E2E-3: zero-write preflight abort -> clean disarm + module unload ===\n");
    reset_harness(1);
    g_card_fail_idx = 0; g_inject_preflight_fail = 1;
    rc = gpu_unlock_init();
    assert(rc == -EOPNOTSUPP && g_module_refs == 0 && !gu_usb4_quarantined);
    assert(!bind_refused(g_bus[0], "nvidia"));
    assert(g_vram_add_calls == 0 && g_fuses_capture_calls == 0 && g_hbm_starts == 0);
    printf("R5-E2E-3 PASS: zero-write preflight abort rc=%d cleanly unloads (module_refs=0), no vram/fuses\n", rc);
    free_harness();

    printf("=== R5-E2E-4: R4 late handover failure after GU_QUIESCED -> pinned, zero vram/fuses ===\n");
    reset_harness(1);
    g_card_fail_idx = 0; g_inject_handover_late_fail = 1;
    rc = gpu_unlock_init();
    assert(rc == 0);
    assert_quarantine_only(1);
    printf("R5-E2E-4 PASS: late handover QUIESCED failure pinned, vram=0 fuses=0 hbm=0 pm=0\n");
    free_harness();

    printf("=== R5-E2E-5: R4 handover ok + gu_overrides_capture() failure -> pinned, zero vram/fuses ===\n");
    reset_harness(1);
    g_card_fail_idx = 0; g_inject_capture_fail = 1;
    rc = gpu_unlock_init();
    assert(rc == 0);
    assert_quarantine_only(1);
    printf("R5-E2E-5 PASS: capture failure pinned, vram=0 fuses=0 hbm=0 pm=0\n");
    free_harness();

    printf("=== R5-E2E-6: R4 PreOS BAR0 write + poll fail (firmware_started=0) -> pinned, zero vram/fuses ===\n");
    reset_harness(1);
    g_card_fail_idx = 0; g_inject_preos_write_fail = 1;
    rc = gpu_unlock_init();
    assert(rc == 0);
    assert_quarantine_only(1);
    printf("R5-E2E-6 PASS: PreOS write-then-fail pinned, vram=0 fuses=0 hbm=0 pm=0\n");
    free_harness();

    printf("=== R5-E2E-7: full success -> override cleared, vram/fuses/HBM/PM attached once ===\n");
    reset_harness(1);
    rc = gpu_unlock_init();
    assert(rc == 0 && g_module_refs == 0 && !gu_usb4_quarantined);
    assert(!bind_refused(g_bus[0], "nvidia"));
    assert(g_vram_add_calls == 1 && g_vram_scheduled_work == 1 && g_fuses_capture_calls == 1 && g_fuses_snapshots == 1);
    assert(g_hbm_starts == 1 && g_pm_adds == 1 && g_relink_queues == 1);
    assert(g_last_prepared_count == 47 && g_boot_launches == 10);
    assert(g_last_launch_start == 45 && g_last_launch_count == 2);
    assert(g_launch_addrs[0] == GU_FBPA_CFG1_OFFSET && g_launch_vals[0] == 0x02669000u);
    assert(g_launch_addrs[1] == GU_LOCAL_MEMORY_RANGE_OFFSET && g_launch_vals[1] == 0x0000028au);
    assert(g_launch_addrs[5] == GU_WPR2_ADDR_HI_OFFSET && g_launch_vals[5] == 0);
    printf("R5-E2E-7 PASS: full success rc=0 override=EMPTY vram=1 fuses=1 hbm=1 pm=1 real_recipe=47 writes/10 launches final_frame=WPR2_HI=0\n");
    free_harness();
    assert(g_module_refs == 0 && g_vram_list_count == 0 && g_fuses_snapshots == 0);

    printf("=== R6-RECIPE-1: REAL ga100 tables + gu_recipe_prepare(0x2082, ecc=false) ===\n");
    {
        const struct gu_card *c = gu_card_find(0x2082);
        struct gu_reg_write *w = NULL;
        size_t n = 0, i, j;
        assert(c && c->chip == 0x170 && c->family == &ga100);
        assert(!ga100.p2p && ga100.link_speed == 0 && ga100.bar1.count == 0 && ga100.relink.count == 0);
        assert(ARRAY_SIZE(ampere_selectors) == 2);
        assert(ARRAY_SIZE(ga100_privileged) == 42);
        assert(ARRAY_SIZE(p2p_privileged) == 8);
        assert(ARRAY_SIZE(ga100_ecc_enable) == 11);
        assert(ARRAY_SIZE(cmp170hx_10gb_geometry) == 2);
        assert(ga100_payload.writes == 6 && ARRAY_SIZE(ga100_slots) == 6);
        {
            const struct gu_reg_write *last = &ga100_privileged[41];
            assert(last->addr == GU_WPR1_ADDR_LO_OFFSET && last->value == 0x1ffffe00u);
            assert(last->keep == 0 && last->check_mask == ~0u && !last->optional);
            assert(ga100_privileged[40].addr == GU_WPR1_ADDR_HI_OFFSET && ga100_privileged[40].value == 0);
        }
        int r = gu_recipe_prepare(c, false, &w, &n);
        assert(r == 0 && n == 47);
        assert(memcmp(&w[0], ampere_selectors, sizeof(ampere_selectors)) == 0);
        assert(memcmp(&w[2], ga100_privileged, sizeof(ga100_privileged)) == 0);
        assert(memcmp(&w[44], &ga100_privileged[41], sizeof(w[44])) == 0);
        assert(w[44].addr == GU_WPR1_ADDR_LO_OFFSET && w[44].value == 0x1ffffe00u);
        assert(memcmp(&w[45], cmp170hx_10gb_geometry, sizeof(cmp170hx_10gb_geometry)) == 0);
        assert(w[45].addr == GU_FBPA_CFG1_OFFSET && w[45].value == 0x02669000u);
        assert(w[46].addr == GU_LOCAL_MEMORY_RANGE_OFFSET && w[46].value == 0x0000028au);
        for (i = 0; i < n; i++) {
            assert(w[i].check_mask != 0 && (u64)w[i].addr + 4 <= 16ull * 1024 * 1024);
            for (j = 0; j < ARRAY_SIZE(p2p_privileged); j++)
                assert(w[i].addr != p2p_privileged[j].addr);
        }
        kfree(w);
        printf("R6-RECIPE-1 PASS: prefix 44->45 (1 idempotent WPR1_LO pad), total=47, geometry=[45,46], zero P2P writes\n");
    }

    printf("=== R6-RECIPE-2: REAL gu_recipe_prepare(0x2082, ecc=true) + variant cards ===\n");
    {
        const struct gu_card *c = gu_card_find(0x2082);
        struct gu_reg_write *w = NULL;
        size_t n = 0;
        int r = gu_recipe_prepare(c, true, &w, &n);
        assert(r == 0 && n == 58);
        assert(memcmp(&w[45], ga100_ecc_enable, sizeof(ga100_ecc_enable)) == 0);
        assert(memcmp(&w[56], cmp170hx_10gb_geometry, sizeof(cmp170hx_10gb_geometry)) == 0);
        /* Final launch starts at i=55 (multiple of 5): idx 55 (last ECC) + 56,57 (geometry). */
        assert(55 % 5 == 0 && (55 + 5 - 1) >= 57);
        kfree(w);

        c = gu_card_find(0x20c2); /* CMP 170HX 8GB: 44->45 + 2 = 47 (ECC off), 45+11+2 = 58 (ECC on) */
        assert(c && gu_recipe_prepare(c, false, &w, &n) == 0 && n == 47);
        assert(w[44].addr == GU_WPR1_ADDR_LO_OFFSET && w[44].value == 0x1ffffe00u);
        assert(w[45].addr == GU_FBPA_CFG1_OFFSET && w[45].value == 0x02779000u);
        assert(w[46].addr == GU_LOCAL_MEMORY_RANGE_OFFSET && w[46].value == 0x0000020bu);
        kfree(w);
        assert(gu_recipe_prepare(c, true, &w, &n) == 0 && n == 58);
        assert(w[56].addr == GU_FBPA_CFG1_OFFSET && w[57].addr == GU_LOCAL_MEMORY_RANGE_OFFSET);
        kfree(w);

        c = gu_card_find(0x20b5); /* A100 80GB: 2 privileged, no geometry, p2p=false */
        assert(c && gu_recipe_prepare(c, false, &w, &n) == 0 && n == 2);
        kfree(w);
        c = gu_card_find(0x2200); /* GA102: p2p=true, ECC off prefix=10; ECC on 18->20 + 4 enable = 24 */
        assert(c && gu_recipe_prepare(c, false, &w, &n) == 0 && n == 10);
        kfree(w);
        assert(c && gu_recipe_prepare(c, true, &w, &n) == 0 && n == 24);
        assert(w[20].addr == GU_FEAT_ECC_0_OFFSET);
        kfree(w);
        c = gu_card_find(0x1e03); /* TU102: selectors=2, ecc_prepare=5 -> 7->10 + 4 enable = 14 */
        assert(c && gu_recipe_prepare(c, false, &w, &n) == 0 && n == 2);
        kfree(w);
        assert(c && gu_recipe_prepare(c, true, &w, &n) == 0 && n == 14);
        assert(w[10].addr == GU_TU102_FEAT_ECC_OFFSET);
        kfree(w);
        printf("R6-RECIPE-2 PASS: GA100 0x2082/0x20c2 ECC-off=47 ECC-on=58 (geometry in final launch 55..59); 20b5=2, 2200=10/24, 1e03=2/14\n");
    }

    printf("=== R6-RECIPE-3: E2E full unlock frames (ECC off + ECC on) with REAL gu_recipe_prepare ===\n");
    reset_harness(1);
    rc = gpu_unlock_init();
    assert(rc == 0 && g_last_prepared_count == 47 && g_boot_launches == 10);
    assert(g_last_launch_start == 45 && g_last_launch_count == 2);
    assert(g_launch_addrs[0] == GU_FBPA_CFG1_OFFSET && g_launch_vals[0] == 0x02669000u);
    for (int j = 1; j <= 4; j++) {
        assert(g_launch_addrs[j] == GU_LOCAL_MEMORY_RANGE_OFFSET && g_launch_vals[j] == 0x0000028au);
    }
    assert(g_launch_addrs[5] == GU_WPR2_ADDR_HI_OFFSET && g_launch_vals[5] == 0);
    printf("R6-RECIPE-3a PASS (ECC off): launches=10 final_launch[45..49]=FBPA_CFG1,LOCAL_RANGE x4,WPR2_HI=0\n");
    free_harness();

    reset_harness(1);
    g_inject_ecc_enabled = 1;
    rc = gpu_unlock_init();
    assert(rc == 0 && g_last_prepared_count == 58 && g_boot_launches == 12);
    assert(g_last_launch_start == 55 && g_last_launch_count == 3);
    assert(g_launch_addrs[0] == GU_NISO_SCRUB_PLM_OFFSET && g_launch_vals[0] == 0xffffffffu);
    assert(g_launch_addrs[1] == GU_FBPA_CFG1_OFFSET && g_launch_vals[1] == 0x02669000u);
    for (int j = 2; j <= 4; j++) {
        assert(g_launch_addrs[j] == GU_LOCAL_MEMORY_RANGE_OFFSET && g_launch_vals[j] == 0x0000028au);
    }
    assert(g_launch_addrs[5] == GU_WPR2_ADDR_HI_OFFSET && g_launch_vals[5] == 0);
    printf("R6-RECIPE-3b PASS (ECC on): launches=12 final_launch[55..59]=NISO_SCRUB_PLM,FBPA_CFG1,LOCAL_RANGE x3,WPR2_HI=0\n");
    free_harness();

    printf("=== R6-RECIPE-4: invalid slots / overflow negative cases & boundary proofs ===\n");
    {
        struct gu_reg_write *w = NULL;
        size_t n = 0;

        /* 4a) ECC requested on family with ecc == NULL (0x20b5 A100 HBM) -> -EINVAL */
        const struct gu_card *a100 = gu_card_find(0x20b5);
        assert(a100 && gu_recipe_prepare(a100, true, &w, &n) == -EINVAL && !w && n == 0);

        /* 4b) Invalid payload slot counts: writes=0, writes=1 (<2), writes=GU_PAYLOAD_MAX_WRITES+1 -> -EINVAL */
        struct gu_payload bad_payload = ga100_payload;
        struct gu_booter bad_booter = sec2_ga100;
        struct gu_family bad_fam = ga100;
        struct gu_card bad_card = *gu_card_find(0x2082);
        bad_booter.payload = &bad_payload;
        bad_fam.booter = &bad_booter;
        bad_card.family = &bad_fam;

        bad_payload.writes = 0;
        assert(gu_recipe_prepare(&bad_card, false, &w, &n) == -EINVAL && !w && n == 0);
        bad_payload.writes = 1;
        assert(gu_recipe_prepare(&bad_card, false, &w, &n) == -EINVAL && !w && n == 0);
        bad_payload.writes = GU_PAYLOAD_MAX_WRITES + 1;
        assert(gu_recipe_prepare(&bad_card, false, &w, &n) == -EINVAL && !w && n == 0);
        bad_payload.writes = 6; /* restore valid slots=5 */

        /* 4c) Oversized geometry suffix (count=6 > slots=5) -> -EINVAL */
        static const struct gu_reg_write oversized_geom[6] = {
            GU_WRITE(GU_FBPA_CFG1_OFFSET, 0x1),
            GU_WRITE(GU_LOCAL_MEMORY_RANGE_OFFSET, 0x2),
            GU_WRITE(GU_FBPA_CFG1_OFFSET, 0x3),
            GU_WRITE(GU_LOCAL_MEMORY_RANGE_OFFSET, 0x4),
            GU_WRITE(GU_FBPA_CFG1_OFFSET, 0x5),
            GU_WRITE(GU_LOCAL_MEMORY_RANGE_OFFSET, 0x6),
        };
        bad_card.privileged.entries = oversized_geom;
        bad_card.privileged.count = ARRAY_SIZE(oversized_geom);
        assert(gu_recipe_prepare(&bad_card, false, &w, &n) == -EINVAL && !w && n == 0);

        /* 4d) ECC enable_count % slots + geometry > slots (4 + 2 = 6 > 5) -> -EINVAL */
        static const struct gu_reg_write four_ecc[4] = {
            GU_WRITE(GU_FEAT_ECC_0_OFFSET, 0x1),
            GU_WRITE(GU_FEAT_ECC_1_OFFSET, 0x2),
            GU_WRITE(GU_FEAT_ECC_2_OFFSET, 0x3),
            GU_WRITE(GU_NISO_SCRUB_PLM_OFFSET, 0xffffffffu),
        };
        struct gu_ecc_recipe bad_ecc = ga100_ecc;
        bad_ecc.enabled.entries = four_ecc;
        bad_ecc.enabled.count = ARRAY_SIZE(four_ecc);
        bad_fam.ecc = &bad_ecc;
        bad_card.privileged = gu_card_find(0x2082)->privileged;
        assert(gu_recipe_prepare(&bad_card, true, &w, &n) == -EINVAL && !w && n == 0);
        bad_fam.ecc = &ga100_ecc;

        /* 4e) Minimal padding: when geometry already fits (p2p=true -> prefix=52, 52%5+2=4<=5), NO extra pad */
        bad_fam.p2p = true;
        assert(gu_recipe_prepare(&bad_card, false, &w, &n) == 0 && n == 54);
        kfree(w); w = NULL; n = 0;

        /* 4f) Zero-prefix guard: prefix=0 + geometry=2 -> no prepared[used-1] underflow */
        bad_fam.p2p = false;
        bad_fam.selectors.count = 0;
        bad_fam.privileged.count = 0;
        assert(gu_recipe_prepare(&bad_card, false, &w, &n) == 0 && n == 2);
        assert(w[0].addr == GU_FBPA_CFG1_OFFSET && w[1].addr == GU_LOCAL_MEMORY_RANGE_OFFSET);
        kfree(w); w = NULL; n = 0;

        printf("R6-RECIPE-4 PASS: null-ecc/writes=0,1,9/geom=6>5/ecc4+geom2=6>5 all -EINVAL; p2p-fit=54 no-extra-pad; zero-prefix=2 safe\n");
    }

    printf("ALL_R6_E2E_ASAN_UBSAN_TESTS_PASSED\n");
    return 0;
}
'''

c_code = harness + fns + tail
with tempfile.TemporaryDirectory(prefix="gpu-unlock-usb4-e2e-") as td:
    td_path = Path(td)
    shim_linux = td_path / "shim" / "linux"
    shim_linux.mkdir(parents=True)
    (shim_linux / "types.h").write_text(
        "#pragma once\n"
        "#include <stdbool.h>\n"
        "#include <stddef.h>\n"
        "#include <stdint.h>\n"
        "#ifndef GPU_UNLOCK_U32_DEFINED\n"
        "#define GPU_UNLOCK_U32_DEFINED\n"
        "typedef uint8_t u8;\n"
        "typedef uint16_t u16;\n"
        "typedef uint32_t u32;\n"
        "typedef uint64_t u64;\n"
        "#endif\n"
    )
    (shim_linux / "kernel.h").write_text("#pragma once\n#include <errno.h>\n")
    (shim_linux / "slab.h").write_text("#pragma once\n")
    (shim_linux / "string.h").write_text("#pragma once\n#include <string.h>\n")
    c_file = td_path / "test-r6-e2e.c"
    c_file.write_text(c_code)
    bin_file = td_path / "test-r6-e2e"
    subprocess.check_call([
        "gcc", "-std=gnu11", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
        "-Wno-unused-variable", "-Wno-unused-but-set-variable",
        "-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-g",
        f"-I{td_path / 'shim'}", f"-I{SRC}",
        str(c_file), "-o", str(bin_file)
    ])
    subprocess.check_call([str(bin_file)])

    # Negative proof: revert ONLY the r6 geometry alignment condition in a copy
    # of the real recipes.c and prove the real gu_recipe_prepare() fails with
    # -EINVAL (-22), exactly as on the v5 cold boot.
    neg_dir = td_path / "neg"
    neg_dir.mkdir()
    recipes_text = (SRC / "recipes.c").read_text()
    needle = (
        "if (prefix && (enable_count ||\n"
        "\t    (card->privileged.count &&\n"
        "\t     card->privileged.count > slots - (prefix % slots))))"
    )
    assert needle in recipes_text, "r6 alignment condition missing from recipes.c!"
    (neg_dir / "recipes.c").write_text(recipes_text.replace(needle, "if (enable_count)", 1))
    neg_c = neg_dir / "neg.c"
    neg_c.write_text(r'''
#include <stdio.h>
#include <stdlib.h>
#define __iomem
#define resource_size_t unsigned long long
#include "recipes.h"
#define GFP_KERNEL 0
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define roundup(x, y) (((x) + (y) - 1) / (y) * (y))
#define __maybe_unused __attribute__((unused))
static void *kcalloc(size_t n, size_t s, int f) { (void)f; return calloc(n, s); }
#include "recipes.c"
int main(void) {
    const struct gu_card *c = gu_card_find(0x2082);
    struct gu_reg_write *w = NULL;
    size_t n = 0;
    int r = gu_recipe_prepare(c, false, &w, &n);
    printf("R6-NEG-UNALIGNED: real gu_recipe_prepare(ecc=false) ret=%d count=%zu (expected -22)\n", r, n);
    free(w);
    return (r == -22 && n == 0) ? 0 : 1;
}
''')
    neg_bin = neg_dir / "neg"
    subprocess.check_call([
        "gcc", "-std=gnu11", "-Wall", "-Wextra", "-Wno-unused-const-variable",
        "-fsanitize=address,undefined", "-g",
        f"-I{td_path / 'shim'}", f"-I{neg_dir}", f"-I{SRC}",
        str(neg_c), "-o", str(neg_bin)
    ])
    subprocess.check_call([str(neg_bin)])
    print("R6-NEG-UNALIGNED PASS: missing geometry roundup reproduces cold-boot -EINVAL (-22)")
