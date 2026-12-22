export const said = (text) => print(text);

export const assert = (ok, why) => {
    if (!ok) throw new Error(`assertion failed: ${why}`);
};

function expect(text, why) {
    assert(why !== undefined, `it didn't throw: ${text}`);
    assert(String(why).includes(text), why);
}

export const raises = (text, f) => {
    let why;
    try { f(); } catch (e) { why = e; }
    expect(text, why);
};

export const rejects = async (text, promise) => {
    let why;
    try { await promise; } catch (e) { why = e; }
    expect(text, why);
};
