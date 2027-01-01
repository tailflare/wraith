// Dear ImGui's C API, dear_bindings' dcimgui, for translate-c. IMGUI_USER_CONFIG must match the C++ build so layouts match.
#pragma once

#include "dcimgui.h"

// A glyph's corners, atlas position and advance. ImFontGlyph has bitfields, which translate-c can't read.
typedef struct WraithGlyph {
    bool visible;
    float advance;
    float x0, y0, x1, y1;
    float u0, v0, u1, v1;
} WraithGlyph;
void wraith_glyph(ImFontBaked* baked, float size, unsigned int letter, WraithGlyph* out);

// For the functions around this. Valid until the frame ends.
ImFontBaked* wraith_baked(ImFont* font, float size);

// Only the advance, which is much quicker.
float wraith_advance(ImFontBaked* baked, float size, unsigned int letter);

// Reloads the text box `id` from its buffer, if it's being typed into.
void wraith_text_changed(ImGuiID id);

// Text is being typed at `caret`, `high` tall.
void wraith_typing(ImVec2 caret, float high);

// Whether the active text box can undo or redo. If it isn't `box`, the last one, its history is cleared first.
bool wraith_box_undoes(ImGuiID* box);

// Gives `key` to `id` this frame and the next, so it doesn't move the focus.
void wraith_own_key(ImGuiKey key, ImGuiID id);

// Moves the current window in front of every other, except popups.
void wraith_to_front(void);

// Calls `each` with this window's draw list, then its children's.
void wraith_each_list(void (*each)(void* ctx, ImDrawList* list), void* ctx);

void wraith_to_back(void);
