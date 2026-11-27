#ifndef SEAL_PYTHON_H
#define SEAL_PYTHON_H

/// Start the embedded interpreter. `home` is the bundle's python/ folder, `app_path` holds
/// seal_bridge.py. Returns NULL on success, or a malloc'd error message the caller frees.
char *seal_py_start(const char *home, const char *app_path);

/// Call seal_bridge.<function>(json_arg) and return its JSON result as a malloc'd UTF-8
/// string the caller frees. Safe to call from any thread once started.
char *seal_py_call(const char *function, const char *json_arg);

#endif
