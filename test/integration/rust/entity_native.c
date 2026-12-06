/* Hand-written pure-C native backing for test/integration/java/entity.idl
 * used by the Rust C-ABI integration test (test_entity.rs).
 */
#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#include "entity.h"

typedef struct Widgets_Widget_s {
    int32_t value;
} WidgetObj;

typedef struct Widgets_Factory_s {
    int _unused;
} FactoryObj;

static FactoryObj g_factory_singleton;

Widgets_Factory test_get_factory(void) {
    return &g_factory_singleton;
}

Widgets_Widget Widgets_Factory_create_widget(Widgets_Factory self, int32_t value) {
    (void)self;
    WidgetObj *w = (WidgetObj *)malloc(sizeof(WidgetObj));
    w->value = value;
    return w;
}

int32_t Widgets_Factory_get_widget_value(Widgets_Factory self, Widgets_Widget w) {
    (void)self;
    return w ? w->value : -1;
}

int32_t Widgets_Widget_get_value(Widgets_Widget self) {
    return self ? self->value : -1;
}

enum { PART_NONE, PART_GEAR, PART_SPRING };

typedef struct {
    int kind;
    int32_t id;
    int32_t value;
} PartObj;

static PartObj g_part_slot;
static Widgets_PartListener g_listener;
static int32_t g_next_part_id = 1;
static int g_part_retired = 0;
static int32_t g_turns = 0;

void Widgets_Factory_set_listener(Widgets_Factory self, const Widgets_PartListener *listener) {
    (void)self;
    if (g_listener.release_listener_data)
        g_listener.release_listener_data(g_listener.listener_data);
    g_listener = listener ? *listener : (Widgets_PartListener){0};
}

void Widgets_Factory_fire_part(Widgets_Factory self) {
    (void)self;
    if (g_listener.on_part)
        g_listener.on_part((Widgets_Gear)&g_part_slot, g_listener.listener_data);
}

static void *part_create(int kind, int32_t value) {
    g_part_retired = 0;
    g_part_slot.kind = kind;
    g_part_slot.id = g_next_part_id++;
    g_part_slot.value = value;
    return &g_part_slot;
}

static int g_listener_failures[3];
bool entity_listener_failed(int reason) {
    if (reason < 1 || reason > 2) return false;
    ++g_listener_failures[reason];
    return true;
}

int32_t test_get_turns(void) { return g_turns; }
int32_t test_get_listener_failures(int32_t reason) {
    return (reason >= 1 && reason <= 2) ? g_listener_failures[reason] : -1;
}

Widgets_Gear Widgets_Factory_create_gear(Widgets_Factory self, int32_t teeth) {
    (void)self;
    return (Widgets_Gear)part_create(PART_GEAR, teeth);
}

Widgets_Spring Widgets_Factory_create_spring(Widgets_Factory self, int32_t rate) {
    (void)self;
    return (Widgets_Spring)part_create(PART_SPRING, rate);
}

static void (*g_retire_fn)(void *ctx, void *handle);
static void *g_retire_ctx;

int entity_is_retired(void *handle) {
    return handle == &g_part_slot && g_part_retired;
}

int entity_retire_observe(void (*fn)(void *ctx, void *handle), void *ctx) {
    if (g_retire_fn != NULL) return 1;
    g_retire_fn = fn;
    g_retire_ctx = ctx;
    return 0;
}

int entity_retire_unobserve(void (*fn)(void *ctx, void *handle), void *ctx) {
    if (g_retire_fn != fn || g_retire_ctx != ctx) return 1;
    g_retire_fn = NULL;
    return 0;
}

void Widgets_Factory_delete_part(Widgets_Factory self, Widgets_Part p) {
    (void)self;
    g_part_retired = 1;
    if (g_retire_fn != NULL) g_retire_fn(g_retire_ctx, p);
}

void Widgets_Factory_forget_part(Widgets_Factory self, Widgets_Part p) {
    (void)self;
    ((PartObj *)p)->kind = PART_NONE;
}

int32_t Widgets_Gear_turn(Widgets_Gear self) {
    (void)self;
    g_turns++;
    return 0;
}

Widgets_Part Widgets_Factory_current_part(Widgets_Factory self) {
    (void)self;
    return g_part_slot.kind == PART_NONE ? NULL : (Widgets_Part)&g_part_slot;
}

static int32_t part_id(void *p) { return ((PartObj *)p)->id; }
static int32_t part_value(void *p, int kind) {
    PartObj *o = (PartObj *)p;
    return o->kind == kind ? o->value : -1;
}

int32_t Widgets_Part_get_id(Widgets_Part self) { return part_id(self); }
int32_t Widgets_Gear_get_id(Widgets_Gear self) { return part_id(self); }
int32_t Widgets_Spring_get_id(Widgets_Spring self) { return part_id(self); }
int32_t Widgets_Gear_get_teeth(Widgets_Gear self) { return part_value(self, PART_GEAR); }
int32_t Widgets_Spring_get_rate(Widgets_Spring self) { return part_value(self, PART_SPRING); }

Widgets_Part Widgets_Gear_as_Widgets_Part(Widgets_Gear child) { return (Widgets_Part)child; }
Widgets_Part Widgets_Spring_as_Widgets_Part(Widgets_Spring child) { return (Widgets_Part)child; }

#ifdef _WIN32
static DWORD WINAPI bg_fire_thread(LPVOID arg) {
    (void)arg;
    Widgets_Factory_fire_part(NULL);
    return 0;
}
int test_fire_part_from_thread(void) {
    HANDLE th = CreateThread(NULL, 0, bg_fire_thread, NULL, 0, NULL);
    if (!th) return 1;
    WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
    return 0;
}
#else
static void *bg_fire_thread(void *arg) {
    (void)arg;
    Widgets_Factory_fire_part(NULL);
    return NULL;
}
int test_fire_part_from_thread(void) {
    pthread_t th;
    if (pthread_create(&th, NULL, bg_fire_thread, NULL) != 0) return 1;
    pthread_join(th, NULL);
    return 0;
}
#endif
