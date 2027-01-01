
/// <reference lib="esnext.disposable" />

/** This script's Wraith, in `.wrs` code and consoles. A plugin's `js` file gets it in `start` instead. */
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
    type Address = number | bigint | object | null | undefined;

    /** A struct itself, like `Example.Weather`, for what's asked of its type. */
    interface Struct<T> { at(address: Address): T | null; }

    /** A struct of any type, like an IK solver's settings. */
    interface Any<T = object> {
        /** The struct or its full name. Always the name when read. */
        type: Struct<T> | string;

        /** Missing fields get their defaults. */
        value?: Partial<T>;
    }

    /** A trait itself, like `Example.Counter`, for what's asked of its type. */
    interface Trait<T> { readonly name: string; readonly type: T | undefined; }

    /** A script's own object in place of a `T`, which needs no `drop`. */
    type Given<T> = Omit<T, "drop" | typeof Symbol.dispose> & { drop?(): void };

    /** A script's own object in place of a `T`, which can leave out `K`. */
    type Partly<T, K extends keyof T> = Omit<T, K> & { [P in K]?: T[P] };

    /** An error of a Skry error set, as thrown. A script's own throws one with an Error whose `name` is one of the set's. */
    interface Error extends globalThis.Error {
        /** The error's name, like `NotFound`. */
        name: string;

        /** What it says, else its name. */
        message: string;

        /** The call it's from. */
        where: string;
    }

    interface HookOptions {
        /** What the handler's `context` parameter gets. */
        context?: any;

        /** True unless it says. */
        enabled?: boolean;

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
