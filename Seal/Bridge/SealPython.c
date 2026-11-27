#include "SealPython.h"

#include <Python/Python.h>
#include <stdlib.h>
#include <string.h>

static PyObject *bridge_module = NULL;

static char *dup_error(const char *prefix, const char *detail) {
    size_t n = strlen(prefix) + (detail ? strlen(detail) : 0) + 3;
    char *out = malloc(n);
    snprintf(out, n, "%s: %s", prefix, detail ? detail : "");
    return out;
}

/// Turn the pending Python exception into a malloc'd string and clear it.
static char *take_exception(const char *prefix) {
    PyObject *exc = PyErr_GetRaisedException();
    const char *text = NULL;
    PyObject *str = NULL;
    if (exc) {
        str = PyObject_Str(exc);
        if (str) text = PyUnicode_AsUTF8(str);
    }
    char *out = dup_error(prefix, text ? text : "unknown error");
    Py_XDECREF(str);
    Py_XDECREF(exc);
    PyErr_Clear();
    return out;
}

char *seal_py_start(const char *home, const char *app_path) {
    if (Py_IsInitialized()) return NULL;

    PyStatus status;
    PyPreConfig preconfig;
    PyConfig config;

    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;
    status = Py_PreInitialize(&preconfig);
    if (PyStatus_Exception(status)) return dup_error("pre-init", status.err_msg);

    PyConfig_InitIsolatedConfig(&config);
    config.buffered_stdio = 0;
    config.write_bytecode = 0;
    config.install_signal_handlers = 0;

    status = PyConfig_SetBytesString(&config, &config.home, home);
    if (PyStatus_Exception(status)) { PyConfig_Clear(&config); return dup_error("home", status.err_msg); }

    status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) return dup_error("init", status.err_msg);

    PyObject *sys_path = PySys_GetObject("path");  // borrowed
    PyObject *p = PyUnicode_FromString(app_path);
    if (sys_path && p) PyList_Insert(sys_path, 0, p);
    Py_XDECREF(p);

    bridge_module = PyImport_ImportModule("seal_bridge");
    char *err = NULL;
    if (!bridge_module) err = take_exception("import seal_bridge");

    // Release the GIL so any thread can take it in seal_py_call.
    PyEval_SaveThread();
    return err;
}

char *seal_py_call(const char *function, const char *json_arg) {
    if (!bridge_module) return strdup("{\"error\":\"Python is not running\"}");

    PyGILState_STATE gil = PyGILState_Ensure();
    char *out = NULL;
    PyObject *result = PyObject_CallMethod(bridge_module, function, "s", json_arg ? json_arg : "");
    if (result && PyUnicode_Check(result)) {
        const char *text = PyUnicode_AsUTF8(result);
        out = strdup(text ? text : "{}");
    } else {
        char *err = take_exception(function);
        // Return a JSON error; escape quotes and backslashes crudely.
        size_t n = strlen(err) * 2 + 16;
        out = malloc(n);
        char *w = out;
        w += sprintf(w, "{\"error\":\"");
        for (const char *r = err; *r && (size_t)(w - out) < n - 4; r++) {
            if (*r == '"' || *r == '\\') *w++ = '\\';
            if ((unsigned char)*r < 0x20) { *w++ = ' '; continue; }
            *w++ = *r;
        }
        sprintf(w, "\"}");
        free(err);
    }
    Py_XDECREF(result);
    PyGILState_Release(gil);
    return out;
}
