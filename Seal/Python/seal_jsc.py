"""yt-dlp JS challenge provider that runs the EJS solver in Apple's JavaScriptCore.

iOS apps can't start subprocesses, so yt-dlp's built-in providers (deno, node,
bun, quickjs) never work there. JavaScriptCore is part of iOS and macOS and has a
plain C API, which we call through ctypes. Importing this module registers the
provider with yt-dlp; it must be imported after yt_dlp and before extraction.
"""
from __future__ import annotations

import ctypes
import threading

from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
from yt_dlp.extractor.youtube.jsc.provider import (
    JsChallengeProvider,
    JsChallengeProviderError,
    JsChallengeRequest,
    register_preference,
    register_provider,
)
from yt_dlp.extractor.youtube.pot._provider import BuiltinIEContentProvider

_JSC_PATH = '/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore'


class _JSC:
    """Minimal ctypes binding to the JavaScriptCore C API."""

    def __init__(self):
        lib = ctypes.CDLL(_JSC_PATH)
        p = ctypes.c_void_p
        self.create_ctx = lib.JSGlobalContextCreate
        self.create_ctx.argtypes = [p]
        self.create_ctx.restype = p
        self.release_ctx = lib.JSGlobalContextRelease
        self.release_ctx.argtypes = [p]
        self.release_ctx.restype = None
        self.str_create = lib.JSStringCreateWithUTF8CString
        self.str_create.argtypes = [ctypes.c_char_p]
        self.str_create.restype = p
        self.str_release = lib.JSStringRelease
        self.str_release.argtypes = [p]
        self.str_release.restype = None
        self.str_max = lib.JSStringGetMaximumUTF8CStringSize
        self.str_max.argtypes = [p]
        self.str_max.restype = ctypes.c_size_t
        self.str_get = lib.JSStringGetUTF8CString
        self.str_get.argtypes = [p, ctypes.c_char_p, ctypes.c_size_t]
        self.str_get.restype = ctypes.c_size_t
        self.evaluate = lib.JSEvaluateScript
        self.evaluate.argtypes = [p, p, p, p, ctypes.c_int, ctypes.POINTER(p)]
        self.evaluate.restype = p
        self.to_string = lib.JSValueToStringCopy
        self.to_string.argtypes = [p, p, ctypes.POINTER(p)]
        self.to_string.restype = p

    def _py_str(self, js_str) -> str:
        size = self.str_max(js_str)
        buf = ctypes.create_string_buffer(size)
        self.str_get(js_str, buf, size)
        return buf.value.decode('utf-8', errors='replace')

    def _value_str(self, ctx, value) -> str:
        exc = ctypes.c_void_p()
        js_str = self.to_string(ctx, value, ctypes.byref(exc))
        if not js_str:
            return '<unprintable>'
        try:
            return self._py_str(js_str)
        finally:
            self.str_release(js_str)

    def run(self, source: str, result_expr: str) -> str:
        """Evaluate `source` in a fresh context, then return `result_expr` as a string."""
        ctx = self.create_ctx(None)
        try:
            for code in (source, result_expr):
                script = self.str_create(code.encode('utf-8'))
                exc = ctypes.c_void_p()
                try:
                    value = self.evaluate(ctx, script, None, None, 1, ctypes.byref(exc))
                finally:
                    self.str_release(script)
                if exc.value:
                    raise JsChallengeProviderError(
                        f'JavaScriptCore error: {self._value_str(ctx, exc)}')
            return self._value_str(ctx, value)
        finally:
            self.release_ctx(ctx)


_jsc_lock = threading.Lock()
_jsc_instance: _JSC | None = None
_jsc_error: str | None = None


def _get_jsc() -> _JSC | None:
    global _jsc_instance, _jsc_error
    with _jsc_lock:
        if _jsc_instance is None and _jsc_error is None:
            try:
                _jsc_instance = _JSC()
            except Exception as e:  # noqa: BLE001
                _jsc_error = str(e)
        return _jsc_instance


# Collects console.log output; the EJS stdin ends with console.log(JSON.stringify(...)).
_CONSOLE_SHIM = '''\
var __sealOut = [];
var console = {
  log: function () { __sealOut.push(Array.prototype.join.call(arguments, ' ')); },
  error: function () {}, warn: function () {}, info: function () {}, debug: function () {},
};
'''


@register_provider
class JavaScriptCoreJCP(EJSBaseJCP, BuiltinIEContentProvider):
    PROVIDER_NAME = 'javascriptcore'
    JS_RUNTIME_NAME = 'javascriptcore'

    def is_available(self, /) -> bool:
        return self._available and _get_jsc() is not None

    def _run_js_runtime(self, stdin: str, /) -> str:
        jsc = _get_jsc()
        if jsc is None:
            raise JsChallengeProviderError(f'JavaScriptCore unavailable: {_jsc_error}')
        with _jsc_lock:
            return jsc.run(_CONSOLE_SHIM + stdin, "__sealOut.join('\\n')")


@register_preference(JavaScriptCoreJCP)
def preference(provider: JsChallengeProvider, requests: list[JsChallengeRequest]) -> int:
    return 1000
