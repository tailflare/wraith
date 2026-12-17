
/** This plugin's Wraith. */
declare const wraith: Wraith.Api;

/** Writes to its log. */
declare function print(...values: any[]): void;

interface Console {
    log(...values: any[]): void;
    info(...values: any[]): void;
    debug(...values: any[]): void;
    warn(...values: any[]): void;
    error(...values: any[]): void;
}

declare var console: Console;

/** Runs a file once, giving its `module.exports`: `./x` is `x.js` beside this one, a bare id that plugin's `lib.js`. */
declare function require(name: string): any;

declare namespace Wraith {
    interface Hooks {
        /**
         * Hooks a game function. `handler` gets its arguments, and what it returns is what the game gets. A parameter
         * named `hook` gets the hook instead, and one named `context` gets `options.context`.
         */
        hook<F extends (...args: any[]) => any>(target: F, handler: (...args: any[]) => ReturnType<F> | void, options?: Script.HookOptions): Script.Hook<F>;

        /** Hooks what's at `address`, called as `target` is. */
        hookAt<F extends (...args: any[]) => any>(address: Script.Address, target: F, handler: (...args: any[]) => ReturnType<F> | void, options?: Script.HookOptions): Script.Hook<F>;
    }
}

/** What the runtime adds to the API. */
declare namespace Wraith.Script {
    /** An address, or a view, which is where it is. */
    type Address = number | bigint | object | null;

    /** A struct itself, like `Example.Weather`, for what's asked of its type. */
    interface Struct<T> { at(address: Address): T | null; }

    /** A script's own object in place of a `T`, which needs no `drop`. */
    type Given<T> = Omit<T, "drop"> & { drop?(): void };

    interface HookOptions {
        /** What the handler's `context` parameter gets. */
        context?: any;

        /** Starts disabled. */
        disabled?: boolean;

        /** The address is a function pointer, like a vtable's, so only calls through it are hooked. */
        pointer?: boolean;

        /** Runs the handler on the game's own stack, for one called very often. */
        direct?: boolean;
    }

    interface Hook<F extends (...args: any[]) => any> {
        /** Calls on: the hook before it, or the game's function. */
        original(...args: Parameters<F>): ReturnType<F>;

        enable(): void;

        /** Calls pass straight on till it's enabled. */
        disable(): void;

        remove(): void;
    }
}
