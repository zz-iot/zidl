/* Hand-written native backing for test/integration/java/entity.idl used by
 * the Python abi3 C extension integration test (test_entity.py).
 */
#define Py_LIMITED_API 0x030A0000
#include <Python.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#include "entity.h"

extern PyObject *zidl_py_rt_handle_new(void *ptr);

typedef struct Widgets_Widget_s {
    int32_t value;
} WidgetObj;

typedef struct Widgets_Factory_s {
    int _unused;
} FactoryObj;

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
Widgets_Gear Widgets_Part_as_Widgets_Gear(Widgets_Part base) {
    return base != NULL && ((PartObj *)base)->kind == PART_GEAR ? (Widgets_Gear)base : NULL;
}
Widgets_Spring Widgets_Part_as_Widgets_Spring(Widgets_Part base) {
    return base != NULL && ((PartObj *)base)->kind == PART_SPRING ? (Widgets_Spring)base : NULL;
}

/* Test-only helpers registered via --python-init-hook entity_py_test_init. */
static FactoryObj g_factory_singleton;

static PyObject *py_get_factory(PyObject *mod, PyObject *args) {
    (void)mod; (void)args;
    PyObject *h = zidl_py_rt_handle_new(&g_factory_singleton);
    if (!h) return NULL;
    PyObject *tag = PyUnicode_FromString("Widgets::Factory");
    if (!tag) { Py_DECREF(h); return NULL; }
    PyObject *pair = PyTuple_New(2);
    if (!pair) { Py_DECREF(h); Py_DECREF(tag); return NULL; }
    PyTuple_SetItem(pair, 0, h);
    PyTuple_SetItem(pair, 1, tag);
    return pair;
}

static PyObject *py_get_turns(PyObject *mod, PyObject *args) {
    (void)mod; (void)args;
    return PyLong_FromLong(g_turns);
}

static PyObject *py_get_listener_failures(PyObject *mod, PyObject *args) {
    (void)mod;
    int reason = 0;
    if (!PyArg_ParseTuple(args, "i", &reason)) return NULL;
    return PyLong_FromLong((reason >= 1 && reason <= 2) ? g_listener_failures[reason] : -1);
}

#ifdef _WIN32
static DWORD WINAPI bg_fire_thread(LPVOID arg) {
    (void)arg;
    Widgets_Factory_fire_part(NULL);
    return 0;
}

static PyObject *py_fire_part_from_thread(PyObject *mod, PyObject *args) {
    (void)mod; (void)args;
    HANDLE th = NULL;
    Py_BEGIN_ALLOW_THREADS
    th = CreateThread(NULL, 0, bg_fire_thread, NULL, 0, NULL);
    if (th != NULL) {
        WaitForSingleObject(th, INFINITE);
        CloseHandle(th);
    }
    Py_END_ALLOW_THREADS
    if (th == NULL) {
        PyErr_SetString(PyExc_RuntimeError, "CreateThread failed");
        return NULL;
    }
    Py_RETURN_NONE;
}
#else
static void *bg_fire_thread(void *arg) {
    (void)arg;
    Widgets_Factory_fire_part(NULL);
    return NULL;
}

static PyObject *py_fire_part_from_thread(PyObject *mod, PyObject *args) {
    (void)mod; (void)args;
    pthread_t th;
    int rc = 0;
    Py_BEGIN_ALLOW_THREADS
    rc = pthread_create(&th, NULL, bg_fire_thread, NULL);
    if (rc == 0) pthread_join(th, NULL);
    Py_END_ALLOW_THREADS
    if (rc != 0) {
        PyErr_SetString(PyExc_RuntimeError, "pthread_create failed");
        return NULL;
    }
    Py_RETURN_NONE;
}
#endif

static PyMethodDef g_test_methods[] = {
    {"test_get_factory", py_get_factory, METH_NOARGS, NULL},
    {"test_get_turns", py_get_turns, METH_NOARGS, NULL},
    {"test_get_listener_failures", py_get_listener_failures, METH_VARARGS, NULL},
    {"test_fire_part_from_thread", py_fire_part_from_thread, METH_NOARGS, NULL},
    {NULL, NULL, 0, NULL}
};

int entity_py_test_init(PyObject *mod) {
    return PyModule_AddFunctions(mod, g_test_methods);
}
