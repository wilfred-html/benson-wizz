"""Run with the Python of a Hermes installation: python hermes-plugin/test_wiz_context.py"""

import importlib.util
import os
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).parent / "wiz-context"
spec = importlib.util.spec_from_file_location("wiz_context", HERE / "__init__.py", submodule_search_locations=[str(HERE)])
wiz = importlib.util.module_from_spec(spec)
sys.modules["wiz_context"] = wiz
spec.loader.exec_module(wiz)

OWNER = {"HERMES_SESSION_CHAT_ID": "42", "HERMES_SESSION_CHAT_TYPE": "dm", "HERMES_SESSION_KEY": "agent:main:telegram:dm:42"}


class SharedContext(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        path = Path(self.folder.name) / "data.db"
        self.store = wiz.Store(lambda: sqlite3.connect(path))
        self.session = dict(OWNER)
        for change in (patch.object(wiz, "store", self.store),
                       patch.object(wiz, "_env", lambda name: self.session.get(name, "")),
                       patch.dict(os.environ, {"TELEGRAM_HOME_CHANNEL": "42"})):
            change.start()
            self.addCleanup(change.stop)

    def ask(self, session, text, platform="telegram", answer=None, turn=None):
        turn = turn or f"{session}-{text}"
        told = wiz._before_turn(session_id=session, turn_id=turn, user_message=text, platform=platform, sender_id="42")
        if answer:
            wiz._after_turn(session_id=session, turn_id=turn, user_message=text, assistant_response=answer, platform=platform)
        wiz._turn_ended(session_id=session, turn_id=turn)
        return (told or {}).get("context", "")

    def test_both_directions_once(self):
        self.assertEqual(self.ask("tg", "book a hotel", answer="Which city?"), "")
        told = self.ask("mac", "Lisbon", "api_server", "Booked.")
        self.assertIn("book a hotel", told)
        self.assertIn("Which city?", told)
        self.assertEqual(self.ask("mac", "thanks", "api_server", "Sure."), "")
        back = self.ask("tg", "is it booked?", answer="Yes.")
        self.assertIn("Lisbon", back)
        self.assertNotIn("book a hotel", back)

    def test_an_answer_that_comes_later_is_news(self):
        wiz._before_turn(session_id="mac", turn_id="t", user_message="long job", platform="api_server")
        self.assertIn("no answer yet", self.ask("tg", "how is it going?", answer="Working."))
        wiz._after_turn(session_id="mac", turn_id="t", user_message="long job", assistant_response="All green.", platform="api_server")
        self.assertIn("All green.", self.ask("tg", "and now?", answer="Done."))

    def test_stopped_work_says_so(self):
        self.ask("mac", "delete it", "api_server")
        self.assertIn("stopped before finishing", self.ask("tg", "hi", answer="Hi."))

    def test_other_people_and_groups_stay_out(self):
        self.ask("mac", "salary figures", "api_server", "Here.")
        self.session.update(HERMES_SESSION_CHAT_ID="7", HERMES_SESSION_KEY="agent:main:telegram:dm:7")
        self.assertEqual(self.ask("guest", "hello", answer="Hello."), "")
        self.session.update(HERMES_SESSION_CHAT_ID="42", HERMES_SESSION_CHAT_TYPE="group", HERMES_SESSION_KEY="agent:main:telegram:group:42")
        self.assertEqual(self.ask("group", "hello", answer="Hello."), "")
        self.session = dict(OWNER)
        self.assertNotIn("hello", self.ask("tg", "hi", answer="Hi."))

    def test_compaction_keeps_the_conversation(self):
        self.ask("tg", "one", answer="1")
        wiz._compacted(session_id="tg2", old_session_id="tg")
        self.assertEqual(self.ask("tg2", "two", answer="2"), "")

    def test_repeating_work_does_not_crowd_out_the_rest(self):
        self.ask("tg", "important", answer="Yes.")
        for hour in range(30):
            wiz._after_turn(session_id=f"cron_ab12_20260101_{hour:06d}", turn_id=f"c{hour}", assistant_response=f"check {hour}", platform="cron")
            self.store.put(f"mac:{hour}", "mac", "", "mac", "done", f"tab {hour}", "ok")
        told = self.ask("mac", "hi", "api_server", "Hi.")
        self.assertIn("important", told)
        self.assertIn("check 29", told)
        self.assertNotIn("check 28", told)
        self.assertLess(len(told), 10_000)

    def test_deleted_conversations_and_old_entries_are_forgotten(self):
        self.ask("tg", "secret plan", answer="Noted.")
        self.store.put("old", "x", "x", "cli", "done", "ancient", "ok", at=time.time() - 40 * 86_400)
        wiz._deleted(session_id="tg")
        self.assertEqual(self.ask("mac", "hi", "api_server", "Hi."), "")

    def test_benson_gets_everything_but_its_own_work(self):
        self.store.put("mac:1", "mac", "", "mac", "done", "own work", "ok")
        self.ask("tg", "find a hotel", answer="The Palms. " + "x" * 5_000)
        entries = self.store.recent("mac")
        self.assertEqual([entry[6] for entry in entries], ["find a hotel"])
        self.assertLessEqual(len(entries[0][7]), 600)


if __name__ == "__main__":
    unittest.main()
