exports.said = (text) => print(text);

exports.assert = (ok, why) => {
    if (!ok) throw new Error(`assertion failed: ${why}`);
};

function expect(text, why) {
    exports.assert(why !== undefined, `it didn't throw: ${text}`);
    exports.assert(why.message.includes(text), why.message);
}

exports.raises = (text, f) => {
    let why;
    try { f(); } catch (e) { why = e; }
    expect(text, why);
};

exports.rejects = async (text, promise) => {
    let why;
    try { await promise; } catch (e) { why = e; }
    expect(text, why);
};
