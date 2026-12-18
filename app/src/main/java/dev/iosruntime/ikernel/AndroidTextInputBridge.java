// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.view.View;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;
import android.text.InputType;

final class AndroidTextInputBridge implements AutoCloseable {
    private final View view;
    interface Sender { void send(String text); }
    private final Sender sender;

    AndroidTextInputBridge(View view, Sender sender) {
        this.view = view;
        this.sender = sender;
    }

    void focus(boolean focused) {
        InputMethodManager ime = view.getContext().getSystemService(InputMethodManager.class);
        if (focused) {
            view.requestFocus();
            ime.restartInput(view);
            ime.showSoftInput(view, InputMethodManager.SHOW_IMPLICIT);
        } else ime.hideSoftInputFromWindow(view.getWindowToken(), 0);
    }

    private void send(String text) { sender.send(text); }

    InputConnection connection(EditorInfo info) {
        info.inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE;
        info.initialSelStart = info.initialSelEnd = 0;
        info.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI;
        return new BaseInputConnection(view, true) {
            @Override public boolean commitText(CharSequence text, int cursor,
                    android.view.inputmethod.TextAttribute attribute) {
                return commitText(text, cursor);
            }
            @Override public boolean commitText(CharSequence text, int cursor) {
                send(text.toString());
                super.finishComposingText();
                getEditable().clear();
                return true;
            }
            @Override public boolean finishComposingText() {
                String text = getEditable().toString();
                if (!text.isEmpty()) send(text);
                super.finishComposingText();
                getEditable().clear();
                return true;
            }
            @Override public boolean deleteSurroundingText(int before, int after) {
                if (getEditable().length() > 0) return super.deleteSurroundingText(before, after);
                for (int i = 0; i < before; i++) send("");
                return after == 0;
            }
            @Override public boolean sendKeyEvent(android.view.KeyEvent event) {
                if (event.getAction() == android.view.KeyEvent.ACTION_DOWN) {
                    if (event.getKeyCode() == android.view.KeyEvent.KEYCODE_DEL) send("");
                    else if (event.getKeyCode() == android.view.KeyEvent.KEYCODE_ENTER) send("\n");
                    else return false;
                }
                return true;
            }
        };
    }

    @Override public void close() { focus(false); }
}
