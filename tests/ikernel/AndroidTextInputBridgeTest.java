// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.text.InputType;
import android.view.View;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.ExtractedTextRequest;
import android.view.inputmethod.InputMethodManager;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;
import org.robolectric.shadow.api.Shadow;
import org.robolectric.shadows.ShadowInputMethodManager;

import static org.junit.Assert.*;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 35, manifest = Config.NONE,
        shadows = AndroidTextInputBridgeTest.SelectionInputMethodManager.class)
public final class AndroidTextInputBridgeTest {
    @Implements(InputMethodManager.class)
    public static class SelectionInputMethodManager extends ShadowInputMethodManager {
        int selectionUpdates;
        int selectionStart;
        int selectionEnd;

        @Implementation
        protected void updateSelection(View view, int start, int end,
                int candidatesStart, int candidatesEnd) {
            selectionUpdates++;
            selectionStart = start;
            selectionEnd = end;
        }
    }

    private static final class Edit {
        final int session;
        final int operation;
        final String text;

        Edit(int session, int operation, byte[] data) {
            this.session = session;
            this.operation = operation;
            this.text = new String(data, StandardCharsets.UTF_8);
        }
    }

    private final List<Edit> edits = new ArrayList<>();
    private AndroidTextInputBridge bridge;
    private SelectionInputMethodManager inputMethod;

    @Before public void setUp() {
        View view = new View(RuntimeEnvironment.getApplication());
        inputMethod = Shadow.extract(view.getContext().getSystemService(InputMethodManager.class));
        bridge = new AndroidTextInputBridge(view,
                (session, operation, data) -> edits.add(new Edit(session, operation, data)));
    }

    @After public void tearDown() {
        bridge.close();
    }

    private static HostLinkProtocol.EditorState state(boolean secure, int selection) {
        HostLinkProtocol.EditorState state = new HostLinkProtocol.EditorState();
        state.flags = secure ? 3 : 1;
        state.selectionStart = selection;
        state.selectionEnd = selection;
        state.markedStart = -1;
        state.markedEnd = -1;
        return state;
    }

    private InputConnection connect(boolean secure) {
        bridge.update(7, state(secure, 0));
        InputConnection connection = bridge.connection(new EditorInfo());
        assertTrue(connection instanceof BaseInputConnection);
        return connection;
    }

    private void assertEdit(int index, int session, int operation, String text) {
        Edit edit = edits.get(index);
        assertEquals(session, edit.session);
        assertEquals(operation, edit.operation);
        assertEquals(text, edit.text);
    }

    private static void assertNoComposition(InputConnection connection) {
        BaseInputConnection base = (BaseInputConnection) connection;
        assertEquals("", base.getEditable().toString());
        assertEquals(-1, BaseInputConnection.getComposingSpanStart(base.getEditable()));
        assertEquals(-1, BaseInputConnection.getComposingSpanEnd(base.getEditable()));
    }

    @Test public void passwordCompositionFinishesWithOneCommit() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("h", 1));
        assertComposition(connection, "h");
        assertTrue(connection.setComposingText("hu", 1));
        assertComposition(connection, "hu");
        assertTrue(connection.finishComposingText());
        assertTrue(connection.finishComposingText());
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(2, 7, HostLinkProtocol.EDIT_COMMIT, "hu");
        assertNoComposition(connection);
    }

    private static void assertComposition(InputConnection connection, String text) {
        BaseInputConnection base = (BaseInputConnection) connection;
        assertEquals(text, base.getEditable().toString());
        assertEquals(0, BaseInputConnection.getComposingSpanStart(base.getEditable()));
        assertEquals(text.length(), BaseInputConnection.getComposingSpanEnd(base.getEditable()));
    }

    @Test public void emptyPasswordCompositionCancelsWithoutCommit() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("h", 1));
        assertTrue(connection.setComposingText("", 1));
        assertTrue(connection.finishComposingText());
        assertEquals(2, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "");
        assertNoComposition(connection);
    }

    @Test public void passwordCommitReplacesComposition() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("h", 1));
        assertTrue(connection.setComposingText("hu", 1));
        assertTrue(connection.commitText("虎", 1));
        assertTrue(connection.finishComposingText());
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(2, 7, HostLinkProtocol.EDIT_COMMIT, "虎");
        assertNoComposition(connection);
    }

    @Test public void emptyPasswordCommitCancelsNativeComposition() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("hu", 1));
        assertTrue(connection.commitText("", 1));
        assertEquals(2, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "");
        assertNoComposition(connection);
    }

    @Test public void directPasswordCommitIsImmediate() {
        InputConnection connection = connect(true);
        assertTrue(connection.commitText("h", 1));
        assertEquals(1, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMMIT, "h");
        assertNoComposition(connection);
    }

    @Test public void passwordTextEditorDisablesPredictionAndLearning() {
        bridge.update(7, state(true, 0));
        EditorInfo info = new EditorInfo();
        assertNotNull(bridge.connection(info));
        assertEquals(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS,
                info.inputType);
        assertTrue((info.imeOptions & EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING) != 0);
    }

    @Test public void passwordNumericEditorsKeepTheirKeyboardTypes() {
        for (int keyboardType : new int[] {4, 11, 8}) {
            HostLinkProtocol.EditorState state = state(true, 0);
            state.keyboardType = keyboardType;
            bridge.update(7, state);
            EditorInfo info = new EditorInfo();
            assertNotNull(bridge.connection(info));
            int expected = InputType.TYPE_CLASS_NUMBER;
            if (keyboardType == 8) expected |= InputType.TYPE_NUMBER_FLAG_DECIMAL;
            assertEquals(expected, info.inputType);
            assertTrue((info.imeOptions & EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING) != 0);
        }
    }

    @Test public void ordinaryEditorRestoresTextAndEditorOptions() {
        InputConnection password = connect(true);
        assertTrue(password.setComposingText("draft", 1));
        HostLinkProtocol.EditorState ordinary = state(false, 3);
        ordinary.keyboardType = 7;
        ordinary.text = "hello".getBytes(StandardCharsets.UTF_8);
        ordinary.length = ordinary.text.length;
        bridge.update(8, ordinary);
        EditorInfo info = new EditorInfo();
        InputConnection connection = bridge.connection(info);
        assertEquals(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS,
                info.inputType);
        assertEquals(0, info.imeOptions & EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        assertEquals(3, info.initialSelStart);
        assertEquals(3, info.initialSelEnd);
        assertEquals("hello", ((BaseInputConnection) connection).getEditable().toString());
        assertEquals("hel", connection.getTextBeforeCursor(10, 0).toString());
        assertEquals("lo", connection.getTextAfterCursor(10, 0).toString());
        assertNoComposition(password);
        assertEquals(1, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "draft");
    }

    @Test public void passwordQueriesDoNotExposePendingComposition() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("hu", 1));
        assertComposition(connection, "hu");
        assertEquals("", connection.getTextBeforeCursor(10, 0).toString());
        assertEquals("", connection.getTextAfterCursor(10, 0).toString());
        assertEquals("", connection.getSelectedText(0).toString());
        assertNull(connection.getExtractedText(new ExtractedTextRequest(), 0));
        assertNull(connection.getSurroundingText(10, 10, 0));
        assertEquals(1, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
    }

    @Test public void directPasswordCommitPreservesSpaces() {
        InputConnection connection = connect(true);
        assertTrue(connection.commitText(" h u ", 1));
        assertEquals(1, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMMIT, " h u ");
        assertNoComposition(connection);
        assertTrue(connection.finishComposingText());
        assertEquals(1, edits.size());
    }

    @Test public void sameSelectionRefreshPreservesPasswordComposition() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("h", 1));
        bridge.update(7, state(true, 0));
        assertTrue(connection.setComposingText("hu", 1));
        bridge.update(7, state(true, 0));
        assertTrue(connection.finishComposingText());
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(2, 7, HostLinkProtocol.EDIT_COMMIT, "hu");
        assertNoComposition(connection);
    }

    @Test public void sessionChangeRejectsOldConnection() {
        InputConnection old = connect(true);
        assertTrue(old.setComposingText("hu", 1));
        bridge.update(8, state(true, 0));
        InputConnection current = bridge.connection(new EditorInfo());
        int sentBeforeStaleCalls = edits.size();
        assertFalse(old.finishComposingText());
        assertFalse(old.commitText("old", 1));
        assertFalse(old.setComposingText("old", 1));
        assertFalse(old.deleteSurroundingText(1, 0));
        assertFalse(old.setSelection(0, 0));
        assertFalse(old.performEditorAction(EditorInfo.IME_ACTION_DONE));
        assertEquals(sentBeforeStaleCalls, edits.size());
        assertTrue(current.commitText("new", 1));
        assertEquals(sentBeforeStaleCalls + 1, edits.size());
        assertEdit(edits.size() - 1, 8, HostLinkProtocol.EDIT_COMMIT, "new");
        assertNoComposition(old);
        assertNoComposition(current);
    }

    @Test public void reverseSelectionOnlySendsOrderedRange() {
        bridge.update(7, state(true, 3));
        InputConnection connection = bridge.connection(new EditorInfo());
        assertTrue(connection.setComposingText("h", 1));
        assertTrue(connection.setSelection(3, 1));
        assertEquals(2, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_SELECT,
                new String(PanelCodec.range(1, 3), StandardCharsets.UTF_8));
        assertNoComposition(connection);
        assertTrue(connection.finishComposingText());
        assertEquals(2, edits.size());
    }

    @Test public void unchangedSelectionSendsOnlySelection() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("h", 1));
        assertTrue(connection.setSelection(0, 0));
        assertTrue(connection.finishComposingText());
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_SELECT,
                new String(PanelCodec.range(0, 0), StandardCharsets.UTF_8));
        assertEdit(2, 7, HostLinkProtocol.EDIT_COMMIT, "h");
        assertNoComposition(connection);
    }

    @Test public void selectionRefreshDoesNotSynthesizeEdits() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("hu", 1));
        bridge.update(7, state(true, 2));
        assertEquals(1, edits.size());
        assertTrue(connection.finishComposingText());
        assertEquals(2, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMMIT, "hu");
        assertNoComposition(connection);
    }

    @Test public void backspaceRoutesDirectlyToNativeEditor() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("h😀", 1));
        assertTrue(connection.deleteSurroundingTextInCodePoints(1, 0));
        assertTrue(connection.deleteSurroundingText(1, 0));
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h😀");
        String range = new String(PanelCodec.range(1, 0), StandardCharsets.UTF_8);
        assertEdit(1, 7, HostLinkProtocol.EDIT_DELETE, range);
        assertEdit(2, 7, HostLinkProtocol.EDIT_DELETE, range);
        assertNoComposition(connection);
        assertTrue(connection.finishComposingText());
        assertEquals(3, edits.size());
    }

    @Test public void actionConfirmsBeforeReturn() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("hu", 1));
        assertTrue(connection.performEditorAction(EditorInfo.IME_ACTION_DONE));
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMMIT, "hu");
        assertEdit(2, 7, HostLinkProtocol.EDIT_RETURN, "");
        assertNoComposition(connection);
    }

    @Test public void closeAndReopenSameSessionInvalidatesOldConnection() {
        InputConnection old = connect(true);
        assertTrue(old.setComposingText("hu", 1));
        old.closeConnection();
        assertNoComposition(old);
        InputConnection current = bridge.connection(new EditorInfo());
        int sentBeforeStaleCall = edits.size();
        assertFalse(old.finishComposingText());
        assertEquals(sentBeforeStaleCall, edits.size());
        assertTrue(current.finishComposingText());
        assertEquals(sentBeforeStaleCall, edits.size());
        assertNoComposition(current);
    }

    private void assertInactive(InputConnection connection) {
        int sent = edits.size();
        assertFalse(connection.commitText("stale", 1));
        assertFalse(connection.setComposingText("stale", 1));
        assertFalse(connection.finishComposingText());
        assertFalse(connection.setComposingRegion(0, 1));
        assertFalse(connection.setSelection(0, 0));
        assertFalse(connection.deleteSurroundingText(1, 0));
        assertFalse(connection.deleteSurroundingTextInCodePoints(1, 0));
        assertFalse(connection.performEditorAction(EditorInfo.IME_ACTION_DONE));
        assertFalse(connection.sendKeyEvent(new android.view.KeyEvent(
                android.view.KeyEvent.ACTION_DOWN, android.view.KeyEvent.KEYCODE_ENTER)));
        assertEquals("", connection.getTextBeforeCursor(10, 0).toString());
        assertEquals("", connection.getTextAfterCursor(10, 0).toString());
        assertEquals("", connection.getSelectedText(0).toString());
        assertNull(connection.getExtractedText(new ExtractedTextRequest(), 0));
        assertNull(connection.getSurroundingText(10, 10, 0));
        assertEquals(sent, edits.size());
    }

    @Test public void reconnectWithReusedSessionRejectsOldConnections() {
        for (boolean secure : new boolean[] {false, true}) {
            InputConnection old = connect(secure);
            assertTrue(old.setComposingText("old", 1));
            bridge.close();
            assertInactive(old);
            assertNull(bridge.connection(new EditorInfo()));
            InputConnection current = connect(secure);
            assertInactive(old);
            assertTrue(current.setComposingText("new", 1));
            old.closeConnection();
            assertComposition(current, "new");
            int sent = edits.size();
            assertTrue(current.finishComposingText());
            assertEquals(sent + 1, edits.size());
            assertEdit(sent, 7, secure ? HostLinkProtocol.EDIT_COMMIT
                    : HostLinkProtocol.EDIT_FINISH, secure ? "new" : "");
        }
    }

    @Test public void screenBridgeReplacementRejectsOldConnections() {
        for (boolean secure : new boolean[] {false, true}) {
            InputConnection old = connect(secure);
            assertTrue(old.setComposingText("old", 1));
            bridge.close();
            bridge = new AndroidTextInputBridge(new View(RuntimeEnvironment.getApplication()),
                    (session, operation, data) -> edits.add(new Edit(session, operation, data)));
            InputConnection current = connect(secure);
            assertTrue(current.setComposingText("new", 1));
            assertInactive(old);
            old.closeConnection();
            assertComposition(current, "new");
            assertTrue(current.commitText("current", 1));
            assertEdit(edits.size() - 1, 7, HostLinkProtocol.EDIT_COMMIT, "current");
        }
    }

    @Test public void replacementConnectionSurvivesLateCloseOfOldConnection() {
        for (boolean secure : new boolean[] {false, true}) {
            InputConnection old = connect(secure);
            assertTrue(old.setComposingText("old", 1));
            InputConnection current = bridge.connection(new EditorInfo());
            assertTrue(current.setComposingText("new", 1));
            assertInactive(old);
            old.closeConnection();
            assertComposition(current, "new");
            assertTrue(current.commitText("current", 1));
            assertEdit(edits.size() - 1, 7, HostLinkProtocol.EDIT_COMMIT, "current");
        }
    }

    @Test public void markingExistingTextDoesNotRewriteTheSelection() {
        HostLinkProtocol.EditorState initial = state(false, 1);
        initial.selectionEnd = 3;
        initial.text = PanelCodec.utf8("a😀b");
        initial.length = initial.text.length;
        bridge.update(7, initial);
        InputConnection connection = bridge.connection(new EditorInfo());
        for (int i = 0; i < 2; i++) {
            assertTrue(connection.setComposingRegion(3, 4));
            assertTrue(connection.finishComposingText());
        }
        assertTrue(edits.isEmpty());
        assertEquals("😀", connection.getSelectedText(0).toString());
        assertTrue(connection.commitText("好", 1));
        assertEquals(1, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMMIT, "好");
        assertEquals("a好b", ((BaseInputConnection) connection).getEditable().toString());
    }

    @Test public void existingRegionIsSelectedOnceWhenCompositionChanges() {
        HostLinkProtocol.EditorState initial = state(false, 4);
        initial.text = PanelCodec.utf8("a😀b");
        initial.length = initial.text.length;
        bridge.update(7, initial);
        InputConnection connection = bridge.connection(new EditorInfo());
        assertTrue(connection.setComposingRegion(1, 3));
        assertTrue(edits.isEmpty());
        assertTrue(connection.setComposingText("h", 1));
        assertTrue(connection.commitText("好", 1));
        assertEquals(3, edits.size());
        assertEquals(HostLinkProtocol.EDIT_SELECT, edits.get(0).operation);
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(2, 7, HostLinkProtocol.EDIT_COMMIT, "好");
        assertEquals("a好b", ((BaseInputConnection) connection).getEditable().toString());
    }

    @Test public void ordinaryCompositionKeepsComposeAndFinishProtocol() {
        InputConnection connection = connect(false);
        assertTrue(connection.setComposingText("h", 1));
        assertTrue(connection.setComposingText("hu", 1));
        assertTrue(connection.finishComposingText());
        assertEquals(3, edits.size());
        assertEdit(0, 7, HostLinkProtocol.EDIT_COMPOSE, "h");
        assertEdit(1, 7, HostLinkProtocol.EDIT_COMPOSE, "hu");
        assertEdit(2, 7, HostLinkProtocol.EDIT_FINISH, "");
        BaseInputConnection base = (BaseInputConnection) connection;
        assertEquals("hu", base.getEditable().toString());
        assertEquals(-1, BaseInputConnection.getComposingSpanStart(base.getEditable()));
    }

    @Test public void secureCompositionSuppressesSelectionEchoUntilCommit() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("hu", 1));
        int updatesBeforeEcho = inputMethod.selectionUpdates;
        HostLinkProtocol.EditorState echo = state(true, 2);
        echo.markedStart = 0;
        echo.markedEnd = 2;
        bridge.update(7, echo);
        assertEquals(updatesBeforeEcho, inputMethod.selectionUpdates);
        assertComposition(connection, "hu");
        assertTrue(connection.commitText("虎", 1));
        bridge.update(7, state(true, 1));
        assertEquals(updatesBeforeEcho + 1, inputMethod.selectionUpdates);
        assertEquals(1, inputMethod.selectionStart);
        assertEquals(1, inputMethod.selectionEnd);
    }

    @Test public void secureCompositionSuppressesSelectionEchoUntilFinish() {
        InputConnection connection = connect(true);
        assertTrue(connection.setComposingText("hu", 1));
        int updatesBeforeEcho = inputMethod.selectionUpdates;
        bridge.update(7, state(true, 2));
        assertEquals(updatesBeforeEcho, inputMethod.selectionUpdates);
        assertComposition(connection, "hu");
        assertTrue(connection.finishComposingText());
        bridge.update(7, state(true, 2));
        assertEquals(updatesBeforeEcho + 1, inputMethod.selectionUpdates);
        assertEquals(2, inputMethod.selectionStart);
        assertEquals(2, inputMethod.selectionEnd);
    }
}
