// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.text.InputType;
import android.text.Selection;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;

final class AndroidTextInputBridge implements AutoCloseable {
    interface Sender { void send(int session, int operation, byte[] data); }
    private final View view;
    private final Sender sender;
    private int session;
    private HostLinkProtocol.EditorState state;
    private EditorConnection current;

    AndroidTextInputBridge(View view, Sender sender) {
        this.view = view;
        this.sender = sender;
    }

    private InputMethodManager ime() {
        return view.getContext().getSystemService(InputMethodManager.class);
    }

    void update(int nextSession, HostLinkProtocol.EditorState next) {
        boolean restart = session != nextSession || state == null || next == null
                || state.flags != next.flags || state.keyboardType != next.keyboardType
                || state.returnKeyType != next.returnKeyType;
        if (restart && current != null && current.secure) current.clearComposition();
        session = nextSession;
        state = next;
        if (session == 0 || state == null) {
            current = null;
            ime().hideSoftInputFromWindow(view.getWindowToken(), 0);
            ime().restartInput(view);
            return;
        }
        if (restart) {
            current = null;
            view.requestFocus();
            ime().restartInput(view);
            ime().showSoftInput(view, InputMethodManager.SHOW_IMPLICIT);
        } else if (current != null && !current.secure) current.restore();
        // The IME owns the active candidate. Secure snapshots have no surrounding text
        // against which it could reconcile a UIKit selection echo.
        if (current != null && current.secure && current.getEditable().length() > 0) return;
        ime().updateSelection(view, state.selectionStart, state.selectionEnd,
                state.markedStart, state.markedEnd);
    }

    void showIfEditing() {
        if (session != 0 && view.hasWindowFocus() && view.isFocused())
            ime().showSoftInput(view, InputMethodManager.SHOW_IMPLICIT);
    }

    InputConnection connection(EditorInfo info) {
        if (session == 0 || state == null) return null;
        boolean secure = (state.flags & 2) != 0;
        int type = InputType.TYPE_CLASS_TEXT;
        switch (state.keyboardType) {
            case 3: type |= InputType.TYPE_TEXT_VARIATION_URI; break;
            case 4: case 11: type = InputType.TYPE_CLASS_NUMBER; break;
            case 5: case 6: type = InputType.TYPE_CLASS_PHONE; break;
            case 7: type |= InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS; break;
            case 8: type = InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_FLAG_DECIMAL; break;
            default: break;
        }
        if (secure) {
            if ((type & InputType.TYPE_MASK_CLASS) == InputType.TYPE_CLASS_TEXT)
                type = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS;
        } else if ((state.flags & 1) == 0 && (type & InputType.TYPE_MASK_CLASS) == InputType.TYPE_CLASS_TEXT)
            type |= InputType.TYPE_TEXT_FLAG_MULTI_LINE;
        info.inputType = type;
        info.initialSelStart = state.selectionStart;
        info.initialSelEnd = state.selectionEnd;
        int action = EditorInfo.IME_ACTION_DONE;
        switch (state.returnKeyType) {
            case 1: action = EditorInfo.IME_ACTION_GO; break;
            case 4: action = EditorInfo.IME_ACTION_NEXT; break;
            case 6: case 9: action = EditorInfo.IME_ACTION_SEARCH; break;
            case 7: action = EditorInfo.IME_ACTION_SEND; break;
            default: if ((state.flags & 1) == 0) action = EditorInfo.IME_ACTION_NONE; break;
        }
        info.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI | action;
        if (secure) info.imeOptions |= EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING;
        if (current != null && current.secure) current.clearComposition();
        current = new EditorConnection(session, secure);
        if (!secure) current.restore();
        return current;
    }

    private final class EditorConnection extends BaseInputConnection {
        final int target;
        final boolean secure;
        boolean localRegion;
        EditorConnection(int target, boolean secure) { super(view, true); this.target = target; this.secure = secure; }
        boolean active() { return current == this && session == target && state != null; }
        void restore() {
            localRegion = false;
            String text = new String(state.text, java.nio.charset.StandardCharsets.UTF_8);
            getEditable().replace(0, getEditable().length(), text);
            removeComposingSpans(getEditable());
            int length = getEditable().length();
            Selection.setSelection(getEditable(), Math.min(length, Math.max(0, state.selectionStart)),
                    Math.min(length, Math.max(0, state.selectionEnd)));
            if (state.markedStart >= 0 && state.markedEnd >= state.markedStart && state.markedEnd <= length)
                super.setComposingRegion(state.markedStart, state.markedEnd);
        }
        // Marking existing text must not move the UIKit selection or rewrite the document.
        void selectRegionForReplacement() {
            if (!localRegion) return;
            localRegion = false;
            int start = getComposingSpanStart(getEditable());
            int end = getComposingSpanEnd(getEditable());
            if (start >= 0 && end > start)
                send(HostLinkProtocol.EDIT_SELECT, PanelCodec.range(start, end));
        }
        boolean send(int operation, byte[] data) {
            if (!active()) return false;
            sender.send(target, operation, data);
            return true;
        }
        @Override public boolean commitText(CharSequence text, int cursor, android.view.inputmethod.TextAttribute attribute) {
            return commitText(text, cursor);
        }
        @Override public boolean commitText(CharSequence text, int cursor) {
            selectRegionForReplacement();
            int operation = secure && text.length() == 0 ? HostLinkProtocol.EDIT_COMPOSE : HostLinkProtocol.EDIT_COMMIT;
            if (!send(operation, PanelCodec.utf8(text))) return false;
            if (secure) clearComposition();
            return secure || super.commitText(text, cursor);
        }
        @Override public boolean setComposingText(CharSequence text, int cursor) {
            selectRegionForReplacement();
            // UIKit owns the marked range even when the secure RTI snapshot omits it.
            if (!send(HostLinkProtocol.EDIT_COMPOSE, PanelCodec.utf8(text))) return false;
            return super.setComposingText(text, cursor);
        }
        @Override public boolean setComposingText(CharSequence text, int cursor, android.view.inputmethod.TextAttribute attribute) {
            return setComposingText(text, cursor);
        }
        void clearComposition() {
            removeComposingSpans(getEditable());
            getEditable().clear();
        }
        @Override public boolean finishComposingText() {
            if (secure) {
                if (!active()) return false;
                int start = getComposingSpanStart(getEditable());
                int end = getComposingSpanEnd(getEditable());
                return start < 0 || end <= start || commitText(getEditable().subSequence(start, end), 1);
            }
            if (!active()) return false;
            if (!localRegion) send(HostLinkProtocol.EDIT_FINISH, new byte[0]);
            localRegion = false;
            return super.finishComposingText();
        }
        @Override public boolean deleteSurroundingText(int before, int after) {
            if (before < 0 || after < 0 || !send(HostLinkProtocol.EDIT_DELETE, PanelCodec.range(before, after))) return false;
            if (secure) clearComposition();
            return secure || super.deleteSurroundingText(before, after);
        }
        @Override public boolean setSelection(int start, int end) {
            if (!active() || start < 0 || end < 0) return false;
            if (secure && (start != state.selectionStart || end != state.selectionEnd)) clearComposition();
            // RTI takes an NSRange, while the IME can select backwards.
            send(HostLinkProtocol.EDIT_SELECT, PanelCodec.range(Math.min(start, end), Math.max(start, end)));
            return secure || super.setSelection(start, end);
        }
        @Override public boolean deleteSurroundingTextInCodePoints(int before, int after) {
            if (!active() || before < 0 || after < 0) return false;
            if (secure) return deleteSurroundingText(before, after);
            String text = getEditable().toString();
            int selectionStart = Selection.getSelectionStart(getEditable());
            int selectionEnd = Selection.getSelectionEnd(getEditable());
            int start = Math.max(0, Math.min(selectionStart, selectionEnd));
            int end = Math.max(start, Math.max(selectionStart, selectionEnd));
            int left = text.offsetByCodePoints(start, -Math.min(before, text.codePointCount(0, start)));
            int right = text.offsetByCodePoints(end, Math.min(after, text.codePointCount(end, text.length())));
            return deleteSurroundingText(start - left, right - end);
        }
        @Override public boolean setComposingRegion(int start, int end) {
            if (!active() || secure || start < 0 || end < start || end > getEditable().length()) return false;
            if (!super.setComposingRegion(start, end)) return false;
            localRegion = state.markedStart < 0 && start != end;
            return true;
        }
        @Override public android.view.inputmethod.ExtractedText getExtractedText(
                android.view.inputmethod.ExtractedTextRequest request, int flags) {
            return active() && !secure ? super.getExtractedText(request, flags) : null;
        }
        @Override public android.view.inputmethod.SurroundingText getSurroundingText(int before, int after, int flags) {
            return active() && !secure ? super.getSurroundingText(before, after, flags) : null;
        }
        @Override public boolean performEditorAction(int action) {
            if (secure && !finishComposingText()) return false;
            return send(HostLinkProtocol.EDIT_RETURN, new byte[0]);
        }
        @Override public CharSequence getTextBeforeCursor(int length, int flags) {
            return active() && !secure ? super.getTextBeforeCursor(length, flags) : "";
        }
        @Override public CharSequence getTextAfterCursor(int length, int flags) {
            return active() && !secure ? super.getTextAfterCursor(length, flags) : "";
        }
        @Override public CharSequence getSelectedText(int flags) {
            return active() && !secure ? super.getSelectedText(flags) : "";
        }
        @Override public boolean sendKeyEvent(KeyEvent event) {
            if (!active()) return false;
            if (event.getKeyCode() != KeyEvent.KEYCODE_DEL && event.getKeyCode() != KeyEvent.KEYCODE_ENTER) return false;
            if (event.getAction() != KeyEvent.ACTION_DOWN) return true;
            return event.getKeyCode() == KeyEvent.KEYCODE_DEL ? deleteSurroundingText(1, 0)
                    : performEditorAction(EditorInfo.IME_ACTION_UNSPECIFIED);
        }
        @Override public void closeConnection() {
            if (secure) clearComposition();
            if (current == this) current = null;
            super.closeConnection();
        }
    }

    @Override public void close() { update(0, null); }
}
