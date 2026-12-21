// Host bridge for the code-mode VM. The module's only imports are a minimal WASI surface (supplied
// deterministically by the host) and the three `host` functions below.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "quickjs.h"
#include "prelude.h"

__attribute__((import_module("host"), import_name("interrupt"))) int32_t host_interrupt(void);
__attribute__((import_module("host"), import_name("sync"))) int32_t host_sync(const char *request, int32_t length);
__attribute__((import_module("host"), import_name("read"))) void host_read(char *destination);

static JSRuntime *runtime;
static JSContext *context;
static char *reply;
static int32_t reply_length;

static int interrupt_handler(JSRuntime *rt, void *opaque) {
    (void)rt;
    (void)opaque;
    return host_interrupt() != 0;
}

static JSValue js_host_sync(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return JS_ThrowTypeError(ctx, "missing request");
    size_t length;
    const char *request = JS_ToCStringLen(ctx, &length, argv[0]);
    if (!request) return JS_EXCEPTION;
    int32_t size = host_sync(request, (int32_t)length);
    JS_FreeCString(ctx, request);
    if (size < 0) return JS_ThrowInternalError(ctx, "host call failed");
    char *buffer = malloc((size_t)size + 1);
    if (!buffer) return JS_ThrowOutOfMemory(ctx);
    host_read(buffer);
    JSValue text = JS_NewStringLen(ctx, buffer, (size_t)size);
    free(buffer);
    return text;
}

static JSValue global_function(const char *name) {
    JSValue global = JS_GetGlobalObject(context);
    JSValue function = JS_GetPropertyStr(context, global, name);
    JS_FreeValue(context, global);
    return function;
}

static void set_reply_from(JSValue value) {
    free(reply);
    reply = NULL;
    reply_length = -1;
    size_t length;
    const char *text = JS_ToCStringLen(context, &length, value);
    if (!text) return;
    reply = malloc(length);
    if (reply) {
        memcpy(reply, text, length);
        reply_length = (int32_t)length;
    }
    JS_FreeCString(context, text);
}

static void set_reply_literal(const char *text) {
    free(reply);
    reply_length = (int32_t)strlen(text);
    reply = malloc((size_t)reply_length);
    if (reply) memcpy(reply, text, (size_t)reply_length);
    else reply_length = -1;
}

// Runs every pending job, then reports the step. A job that throws past the program (an interrupt or out of
// memory) ends the execution.
static int32_t finish_step(void) {
    for (;;) {
        JSContext *job_context;
        int status = JS_ExecutePendingJob(runtime, &job_context);
        if (status == 0) break;
        if (status < 0) {
            JSValue exception = JS_GetException(context);
            const char *message = JS_ToCString(context, exception);
            JSValue fatal = JS_NewObject(context);
            JS_SetPropertyStr(context, fatal, "state", JS_NewString(context, "fatal"));
            JS_SetPropertyStr(context, fatal, "error", JS_NewString(context, message ? message : "unknown error"));
            if (message) JS_FreeCString(context, message);
            JS_FreeValue(context, exception);
            JSValue json = JS_JSONStringify(context, fatal, JS_UNDEFINED, JS_UNDEFINED);
            set_reply_from(json);
            JS_FreeValue(context, json);
            JS_FreeValue(context, fatal);
            return reply_length;
        }
    }
    JSValue step = global_function("__cm_step");
    JSValue text = JS_Call(context, step, JS_UNDEFINED, 0, NULL);
    JS_FreeValue(context, step);
    if (JS_IsException(text)) {
        JS_FreeValue(context, JS_GetException(context));
        set_reply_literal("{\"state\":\"fatal\",\"error\":\"the VM could not report its state\"}");
        return reply_length;
    }
    set_reply_from(text);
    JS_FreeValue(context, text);
    return reply_length;
}

__attribute__((export_name("cm_init")))
int32_t cm_init(uint32_t memory_limit, uint32_t stack_limit, uint32_t seed_high, uint32_t seed_low) {
    runtime = JS_NewRuntime();
    if (!runtime) return -1;
    JS_SetMemoryLimit(runtime, memory_limit);
    JS_SetMaxStackSize(runtime, stack_limit);
    JS_SetInterruptHandler(runtime, interrupt_handler, NULL);
    context = JS_NewContextRaw(runtime);
    if (!context) return -2;
    if (JS_AddIntrinsicBaseObjects(context) || JS_AddIntrinsicDate(context) || JS_AddIntrinsicEval(context)
        || JS_AddIntrinsicRegExp(context) || JS_AddIntrinsicJSON(context) || JS_AddIntrinsicProxy(context)
        || JS_AddIntrinsicMapSet(context) || JS_AddIntrinsicTypedArrays(context) || JS_AddIntrinsicPromise(context)
        || JS_AddIntrinsicBigInt(context)) {
        return -3;
    }
    JS_AddIntrinsicRegExpCompiler(context);
    JSValue global = JS_GetGlobalObject(context);
    JS_SetPropertyStr(context, global, "__cm_host_sync", JS_NewCFunction(context, js_host_sync, "__cm_host_sync", 1));
    JS_FreeValue(context, global);
    JSValue prelude = JS_Eval(context, (const char *)codemode_prelude_js, codemode_prelude_js_len, "<prelude>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(prelude)) {
        JS_FreeValue(context, JS_GetException(context));
        return -4;
    }
    JS_FreeValue(context, prelude);
    JSValue seed = global_function("__cm_seed");
    JSValue arguments[2] = { JS_NewUint32(context, seed_high), JS_NewUint32(context, seed_low) };
    JSValue seeded = JS_Call(context, seed, JS_UNDEFINED, 2, arguments);
    JS_FreeValue(context, seed);
    if (JS_IsException(seeded)) return -5;
    JS_FreeValue(context, seeded);
    return 0;
}

// The source is the body of an async function: top-level await and return both work. Line 1 of the source is
// line 1 of program.js, so stack traces point at the model's own lines.
__attribute__((export_name("cm_run")))
int32_t cm_run(const char *source, int32_t length) {
    static const char head[] = "__cm_main((async () => {";
    static const char tail[] = "\n})());";
    size_t total = sizeof(head) - 1 + (size_t)length + sizeof(tail) - 1;
    char *wrapped = malloc(total + 1);
    if (!wrapped) return -1;
    memcpy(wrapped, head, sizeof(head) - 1);
    memcpy(wrapped + sizeof(head) - 1, source, (size_t)length);
    memcpy(wrapped + sizeof(head) - 1 + (size_t)length, tail, sizeof(tail) - 1);
    wrapped[total] = 0;
    JSValue value = JS_Eval(context, wrapped, total, "program.js", JS_EVAL_TYPE_GLOBAL);
    free(wrapped);
    if (JS_IsException(value)) {
        JSValue exception = JS_GetException(context);
        JSValue report = JS_NewObject(context);
        JS_SetPropertyStr(context, report, "state", JS_NewString(context, "threw"));
        JS_SetPropertyStr(context, report, "issued", JS_NewArray(context));
        JS_SetPropertyStr(context, report, "output", JS_NewArray(context));
        const char *message = JS_ToCString(context, exception);
        JS_SetPropertyStr(context, report, "error", JS_NewString(context, message ? message : "SyntaxError"));
        if (message) JS_FreeCString(context, message);
        JSValue stack = JS_GetPropertyStr(context, exception, "stack");
        if (JS_IsString(stack)) JS_SetPropertyStr(context, report, "stack", stack);
        else JS_FreeValue(context, stack);
        JS_FreeValue(context, exception);
        JSValue json = JS_JSONStringify(context, report, JS_UNDEFINED, JS_UNDEFINED);
        set_reply_from(json);
        JS_FreeValue(context, json);
        JS_FreeValue(context, report);
        return reply_length;
    }
    JS_FreeValue(context, value);
    return finish_step();
}

// Delivers one nested-call result: {"id": n, "ok": true, "value": "<json>"} or {"id": n, "ok": false, "error": "..."}.
__attribute__((export_name("cm_deliver")))
int32_t cm_deliver(const char *delivery, int32_t length) {
    JSValue settle = global_function("__cm_settle");
    JSValue text = JS_NewStringLen(context, delivery, (size_t)length);
    JSValue settled = JS_Call(context, settle, JS_UNDEFINED, 1, &text);
    JS_FreeValue(context, text);
    JS_FreeValue(context, settle);
    if (JS_IsException(settled)) {
        JS_FreeValue(context, JS_GetException(context));
        set_reply_literal("{\"state\":\"fatal\",\"error\":\"malformed delivery\"}");
        return reply_length;
    }
    JS_FreeValue(context, settled);
    return finish_step();
}

__attribute__((export_name("cm_take")))
void cm_take(char *destination) {
    if (reply && reply_length > 0) memcpy(destination, reply, (size_t)reply_length);
}

__attribute__((export_name("cm_alloc")))
void *cm_alloc(int32_t size) {
    return malloc((size_t)size);
}

__attribute__((export_name("cm_free")))
void cm_free(void *pointer) {
    free(pointer);
}
