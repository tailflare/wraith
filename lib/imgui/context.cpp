// The thread-local current context `imgui_config.h` names as `GImGui`.

#include "imgui.h"
#include "imgui_internal.h"

// The same as in imgui_widgets.cpp, for a text box's undo.
namespace ImStb {
#include "imstb_textedit.h"
}

thread_local ImGuiContext* wraith_imgui_context = nullptr;

// c.h's `WraithGlyph`.
struct WraithGlyph {
    bool visible;
    float advance;
    float x0, y0, x1, y1;
    float u0, v0, u1, v1;
};

extern "C" ImFontBaked* wraith_baked(ImFont* font, float size) {
    // Bigger than ImGui bakes is that stretched
    return font->GetFontBaked(size > 1 ? ImMin(size, IMGUI_FONT_SIZE_MAX) : 1.0f, wraith_imgui_context->CurrentPixelDensity);
}

extern "C" float wraith_advance(ImFontBaked* baked, float size, unsigned int letter) {
    return baked->GetCharAdvance((ImWchar)letter) * (size / baked->Size);
}

extern "C" void wraith_glyph(ImFontBaked* baked, float size, unsigned int letter, WraithGlyph* out) {
    const ImFontGlyph* g = baked->FindGlyph((ImWchar)letter);
    const float s = size / baked->Size;
    *out = {g->Visible != 0, g->AdvanceX * s, g->X0 * s, g->Y0 * s, g->X1 * s, g->Y1 * s, g->U0, g->V0, g->U1, g->V1};
}

// Reloads the text box `id` from its buffer, if it's being typed into.
extern "C" void wraith_text_changed(ImGuiID id) {
    if (ImGuiInputTextState* state = ImGui::GetInputTextState(id)) state->ReloadUserBufAndMoveToEnd();
}

// As ImGui's text boxes do while they're typed into.
extern "C" void wraith_typing(ImVec2 caret, float high) {
    ImGuiContext& g = *wraith_imgui_context;
    ImGuiWindow* window = ImGui::GetCurrentWindow();
    g.WantTextInputNextFrame = 1;
    g.PlatformImeData.WantVisible = g.PlatformImeData.WantTextInput = true;
    g.PlatformImeData.InputPos = caret;
    g.PlatformImeData.InputLineHeight = high;
    g.PlatformImeData.ViewportId = window->Viewport->ID;
}

extern "C" bool wraith_box_undoes(ImGuiID* box) {
    ImGuiContext& g = *wraith_imgui_context;
    ImGuiInputTextState& state = g.InputTextState;
    const ImGuiID now = g.ActiveId != 0 && g.ActiveId == state.ID ? g.ActiveId : 0;
    if (now == 0) {
        *box = 0;
        return false;
    }
    ImStb::StbUndoState& undo = state.Stb->undostate;
    if (now != *box) {
        *box = now;
        undo.undo_point = 0;
        undo.undo_char_point = 0;
        undo.redo_point = IMSTB_TEXTEDIT_UNDOSTATECOUNT;
        undo.redo_char_point = IMSTB_TEXTEDIT_UNDOCHARCOUNT;
        return false;
    }
    return undo.undo_point > 0 || undo.redo_point < IMSTB_TEXTEDIT_UNDOSTATECOUNT;
}

extern "C" void wraith_own_key(ImGuiKey key, ImGuiID id) {
    ImGui::SetKeyOwner(key, id);
}

extern "C" void wraith_to_front() {
    ImGui::BringWindowToDisplayFront(ImGui::GetCurrentWindow());
    for (const ImGuiPopupData& popup : wraith_imgui_context->OpenPopupStack)
        if (popup.Window) ImGui::BringWindowToDisplayFront(popup.Window);
}

static void each_list(ImGuiWindow* window, void (*each)(void*, ImDrawList*), void* ctx) {
    each(ctx, window->DrawList);
    for (ImGuiWindow* child : window->DC.ChildWindows) each_list(child, each, ctx);
}

extern "C" void wraith_each_list(void (*each)(void* ctx, ImDrawList* list), void* ctx) {
    each_list(ImGui::GetCurrentWindow(), each, ctx);
}

extern "C" void wraith_every_list(void (*each)(void* ctx, ImDrawList* list, const ImGuiViewport* in, bool covers), void* ctx) {
    for (ImGuiWindow* window : wraith_imgui_context->Windows) {
        if (!window->Active || window->Hidden || window->Viewport == nullptr) continue;
        const ImVec2 size = window->Viewport->Size;
        each(ctx, window->DrawList, window->Viewport, window->Size.x >= size.x && window->Size.y >= size.y);
    }
}

extern "C" void wraith_to_back() {
    ImGui::BringWindowToDisplayBack(ImGui::GetCurrentWindow());
}
