// Code-mode program API. Runs once per fresh VM before the program; everything the host needs is reached
// through the non-writable __cm_* functions the C glue calls.
(() => {
    "use strict";
    const define = (name, value) => Object.defineProperty(globalThis, name, { value, writable: false, configurable: false, enumerable: false });
    const hostSync = globalThis.__cm_host_sync;
    delete globalThis.__cm_host_sync;

    let issued = [];
    let output = [];
    let nextCallID = 1;
    const pending = new Map();
    let state = "running";
    let result;
    let failure;

    // xorshift64* seeded by the host, so Math.random is replayable.
    let seed = 1n;
    const mask = (1n << 64n) - 1n;
    define("__cm_seed", (hi, lo) => {
        seed = ((BigInt(hi >>> 0) << 32n) | BigInt(lo >>> 0)) & mask;
        if (seed === 0n) seed = 1n;
    });
    Math.random = function random() {
        seed ^= seed >> 12n;
        seed ^= (seed << 25n) & mask;
        seed ^= seed >> 27n;
        const value = (seed * 2685821657736338717n) & mask;
        return Number(value >> 11n) / 9007199254740992;
    };

    const sync = (request) => {
        const reply = JSON.parse(hostSync(JSON.stringify(request)));
        if (!reply.ok) throw new Error(reply.error);
        return reply.value;
    };
    const asyncSync = (request) => {
        try {
            return Promise.resolve(sync(request));
        } catch (error) {
            return Promise.reject(error);
        }
    };

    const callTool = (name, args) => new Promise((resolve, reject) => {
        const id = nextCallID++;
        let encoded;
        try {
            encoded = JSON.stringify(args === undefined ? {} : args);
        } catch (error) {
            reject(new TypeError(`Arguments to ${name} must be JSON: ${error.message}`));
            return;
        }
        pending.set(id, { resolve, reject });
        issued.push({ id, tool: name, arguments: encoded === undefined ? "{}" : encoded });
    });

    const tools = new Proxy(Object.freeze({}), {
        get(_, name) {
            if (typeof name !== "string" || name === "then") return undefined;
            return (args) => callTool(name, args);
        },
        has() { return false; },
        set() { return false; },
        defineProperty() { return false; },
    });
    define("tools", tools);

    const render = (value) => {
        if (typeof value === "string") return value;
        if (value instanceof Error) return value.stack ? `${value}\n${value.stack}` : String(value);
        try {
            const json = JSON.stringify(value, null, 2);
            return json === undefined ? String(value) : json;
        } catch (_) {
            return String(value);
        }
    };
    const print = (prefix) => (...values) => {
        output.push({ kind: "text", value: prefix + values.map(render).join(" ") });
    };
    define("text", print(""));
    define("console", Object.freeze({
        log: print(""), info: print(""), debug: print(""),
        warn: print("[warn] "), error: print("[error] "),
    }));
    define("image", (dataURL) => {
        if (typeof dataURL !== "string" || !/^data:image\/[a-z0-9.+-]+;base64,/i.test(dataURL)) {
            throw new TypeError("image() takes a base64 data URL such as data:image/png;base64,...");
        }
        output.push({ kind: "image", value: dataURL });
    });

    define("listTools", (namespace) => asyncSync({ op: "listTools", namespace }));
    define("searchTools", (query, options) => asyncSync({ op: "searchTools", query, options: options === undefined ? {} : options }));
    define("describeTool", (names) => asyncSync({ op: "describeTool", names }));
    define("store", (key, value) => {
        let encoded;
        try {
            encoded = JSON.stringify(value);
        } catch (error) {
            return Promise.reject(new TypeError(`store() takes JSON values: ${error.message}`));
        }
        if (encoded === undefined) return Promise.reject(new TypeError("store() takes JSON values"));
        return asyncSync({ op: "store", key: String(key), value: encoded });
    });
    define("load", (key) => asyncSync({ op: "load", key: String(key) }).then((encoded) => (encoded === null ? undefined : JSON.parse(encoded))));

    define("__cm_main", (promise) => {
        promise.then(
            (value) => { state = "returned"; result = value; },
            (error) => { state = "threw"; failure = error; },
        );
    });

    define("__cm_settle", (encoded) => {
        const delivery = JSON.parse(encoded);
        const waiter = pending.get(delivery.id);
        if (!waiter) return;
        pending.delete(delivery.id);
        if (delivery.ok) {
            waiter.resolve(delivery.value === undefined ? undefined : JSON.parse(delivery.value));
        } else {
            waiter.reject(new Error(delivery.error));
        }
    });

    define("__cm_step", () => {
        const step = { issued, output, state };
        issued = [];
        output = [];
        if (state === "returned" && result !== undefined) {
            try {
                const json = JSON.stringify(result);
                if (json !== undefined) step.value = json;
            } catch (error) {
                step.state = "threw";
                step.error = `The return value isn't JSON: ${error.message}`;
            }
        } else if (state === "threw") {
            step.error = failure instanceof Error ? `${failure.name}: ${failure.message}` : `Uncaught ${render(failure)}`;
            if (failure instanceof Error && failure.stack) step.stack = String(failure.stack);
        }
        return JSON.stringify(step);
    });

    for (const name of ["WeakRef", "FinalizationRegistry"]) delete globalThis[name];
})();
