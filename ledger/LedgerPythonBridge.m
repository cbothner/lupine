#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

typedef char *(*LedgerPDFExtractCallback)(const char *requestJSON);

#if TARGET_OS_IPHONE
#import <Python/Python.h>

static dispatch_queue_t gPythonQueue = nil;
static BOOL gPythonInitialized = NO;
static NSString *gInitError = nil;
static PyObject *gRunRequestFunc = NULL;
static LedgerPDFExtractCallback gActivePDFCallback = NULL;

static PyObject *ledger_native_pdf_extract(PyObject *self, PyObject *args) {
    (void)self;
    const char *requestJSON = NULL;
    if (!PyArg_ParseTuple(args, "s", &requestJSON)) {
        return NULL;
    }
    if (gActivePDFCallback == NULL) {
        PyErr_SetString(PyExc_RuntimeError, "Native PDF extractor callback is not registered");
        return NULL;
    }
    char *response = gActivePDFCallback(requestJSON);
    if (response == NULL) {
        PyErr_SetString(PyExc_RuntimeError, "Native PDF extractor returned null");
        return NULL;
    }
    PyObject *result = PyUnicode_FromString(response);
    free(response);
    return result;
}

static PyMethodDef LedgerNativeMethods[] = {
    {"pdf_extract", ledger_native_pdf_extract, METH_VARARGS, "Extract text from a PDF via PDFKit."},
    {NULL, NULL, 0, NULL}
};

static struct PyModuleDef LedgerNativeModule = {
    PyModuleDef_HEAD_INIT,
    "_ledger_native",
    "Native Swift bridge for Ledger iOS Python importers.",
    -1,
    LedgerNativeMethods
};

static PyObject *PyInit__ledger_native(void) {
    return PyModule_Create(&LedgerNativeModule);
}

static NSString *fetchPythonErrorString(void) {
    PyObject *exc = PyErr_GetRaisedException();
    if (exc == NULL) {
        return @"Unknown Python error";
    }
    PyObject *strObj = PyObject_Str(exc);
    NSString *message = @"Python exception";
    if (strObj != NULL) {
        const char *utf8 = PyUnicode_AsUTF8(strObj);
        if (utf8 != NULL) {
            message = [NSString stringWithUTF8String:utf8] ?: message;
        }
        Py_DECREF(strObj);
    }
    Py_DECREF(exc);
    return message;
}

static char *makeJSONError(NSString *message) {
    NSDictionary *payload = @{
        @"ok": @NO,
        @"error": message ?: @"Embedded Python error"
    };
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (data == nil) {
        return strdup("{\"ok\":false,\"error\":\"Embedded Python error\"}");
    }
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return strdup([json UTF8String]);
}

static BOOL ensurePythonInitialized(void) {
    if (gPythonInitialized) {
        return YES;
    }
    if (gInitError != nil) {
        return NO;
    }

    NSString *resourcePath = [[NSBundle mainBundle] resourcePath];
    if (resourcePath.length == 0) {
        gInitError = @"App bundle resourcePath is unavailable.";
        return NO;
    }

    NSString *pythonHome = [resourcePath stringByAppendingPathComponent:@"python"];
    NSString *runtimePath = [resourcePath stringByAppendingPathComponent:@"PythonRuntime"];

    setenv("NO_COLOR", "1", 1);
    setenv("PYTHON_COLORS", "0", 1);
    setenv("PYTHONDONTWRITEBYTECODE", "1", 1);

    if (PyImport_AppendInittab("_ledger_native", PyInit__ledger_native) == -1) {
        gInitError = @"Failed to register _ledger_native module.";
        return NO;
    }

    PyPreConfig preconfig;
    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;

    PyStatus status = Py_PreInitialize(&preconfig);
    if (PyStatus_Exception(status)) {
        gInitError = [NSString stringWithFormat:@"Python pre-initialization failed: %s", status.err_msg ?: "unknown"];
        return NO;
    }

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.buffered_stdio = 0;
    config.write_bytecode = 0;
    config.install_signal_handlers = 0;

    wchar_t *wHome = Py_DecodeLocale([pythonHome UTF8String], NULL);
    if (wHome == NULL) {
        PyConfig_Clear(&config);
        gInitError = @"Could not decode PYTHONHOME path.";
        return NO;
    }
    status = PyConfig_SetString(&config, &config.home, wHome);
    PyMem_RawFree(wHome);
    if (PyStatus_Exception(status)) {
        gInitError = [NSString stringWithFormat:@"Failed to set PYTHONHOME: %s", status.err_msg ?: "unknown"];
        PyConfig_Clear(&config);
        return NO;
    }

    status = PyConfig_Read(&config);
    if (PyStatus_Exception(status)) {
        gInitError = [NSString stringWithFormat:@"Failed to read Python config: %s", status.err_msg ?: "unknown"];
        PyConfig_Clear(&config);
        return NO;
    }

    // Let Py_InitializeFromConfig compute the stdlib + lib-dynload search paths from config.home,
    // then prepend PythonRuntime to sys.path immediately afterward.
    status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        gInitError = [NSString stringWithFormat:@"Python initialization failed: %s", status.err_msg ?: "unknown"];
        return NO;
    }

    PyObject *sysPath = PySys_GetObject("path");
    if (sysPath != NULL && PyList_Check(sysPath)) {
        PyObject *pyRuntime = PyUnicode_FromString([runtimePath UTF8String]);
        if (pyRuntime != NULL) {
            PyList_Insert(sysPath, 0, pyRuntime);
            Py_DECREF(pyRuntime);
        }
    }

    PyObject *runnerModule = PyImport_ImportModule("ledger_import_runner");
    if (runnerModule == NULL) {
        gInitError = [NSString stringWithFormat:@"Failed to import ledger_import_runner from %@: %@", runtimePath, fetchPythonErrorString()];
        return NO;
    }

    gRunRequestFunc = PyObject_GetAttrString(runnerModule, "run_request");
    Py_DECREF(runnerModule);
    if (gRunRequestFunc == NULL || !PyCallable_Check(gRunRequestFunc)) {
        Py_XDECREF(gRunRequestFunc);
        gRunRequestFunc = NULL;
        gInitError = @"ledger_import_runner.run_request is missing or not callable.";
        return NO;
    }

    gPythonInitialized = YES;
    // Release the GIL so subsequent calls on any GCD thread can safely acquire it via PyGILState_Ensure.
    PyEval_SaveThread();
    return YES;
}

char *LedgerPythonRunJSON(const char *requestJSON, LedgerPDFExtractCallback pdfCallback) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gPythonQueue = dispatch_queue_create("com.cameronbothner.ledger.python", DISPATCH_QUEUE_SERIAL);
    });

    __block char *output = NULL;
    dispatch_sync(gPythonQueue, ^{
        if (!ensurePythonInitialized()) {
            output = makeJSONError(gInitError ?: @"Embedded Python failed to initialize.");
            return;
        }

        PyGILState_STATE gstate = PyGILState_Ensure();
        gActivePDFCallback = pdfCallback;
        PyObject *arg = PyUnicode_FromString(requestJSON ?: "{}");
        if (arg == NULL) {
            gActivePDFCallback = NULL;
            output = makeJSONError(fetchPythonErrorString());
            PyGILState_Release(gstate);
            return;
        }

        PyObject *res = PyObject_CallOneArg(gRunRequestFunc, arg);
        Py_DECREF(arg);
        gActivePDFCallback = NULL;

        if (res == NULL) {
            output = makeJSONError(fetchPythonErrorString());
            PyGILState_Release(gstate);
            return;
        }

        const char *utf8 = PyUnicode_AsUTF8(res);
        if (utf8 == NULL) {
            Py_DECREF(res);
            output = makeJSONError(fetchPythonErrorString());
            PyGILState_Release(gstate);
            return;
        }

        output = strdup(utf8);
        Py_DECREF(res);
        PyGILState_Release(gstate);
    });
    return output;
}

#else

char *LedgerPythonRunJSON(const char *requestJSON, LedgerPDFExtractCallback pdfCallback) {
    (void)requestJSON;
    (void)pdfCallback;
    return strdup("{\"ok\":false,\"error\":\"Embedded CPython bridge is iOS-only.\"}");
}

#endif
