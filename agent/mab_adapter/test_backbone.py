"""Backbone request-shaping tests (no network).

The only thing worth pinning here is which fields reach the wire. Reasoning
models pin their sampling params (kimi-k3 via the opencode-go gateway 400s on
ANY explicit temperature except 1), so "omit the field" has to be a real,
tested mode, not an accident of a falsy default.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import backbone as bb  # noqa: E402


class _Recorder:
    """Stands in for the OpenAI client; records the create() kwargs."""

    def __init__(self):
        self.kwargs = None
        self.chat = self

    @property
    def completions(self):
        return self

    def create(self, **kwargs):
        self.kwargs = kwargs

        class _Msg:
            content = "hi"

        class _Choice:
            message = _Msg()

        class _Resp:
            choices = [_Choice()]
        return _Resp()


def _call(temperature):
    b = bb.Backbone(url="http://x/v1", model="m", key="k",
                    temperature=temperature)
    rec = _Recorder()
    b._client = rec
    assert b.chat("sys", "user", max_tokens=99) == "hi"
    return rec.kwargs


def test_explicit_temperature_is_sent():
    kw = _call(0)
    assert kw["temperature"] == 0, kw
    assert kw["max_tokens"] == 99, kw
    print("ok test_explicit_temperature_is_sent")


def test_none_temperature_omits_the_field():
    kw = _call(None) if bb.DEFAULT_TEMP is None else None
    if kw is None:
        # DEFAULT_TEMP is set in this environment, so temperature=None means
        # "fall back to the default". Drive the None path directly instead.
        b = bb.Backbone(url="http://x/v1", model="m", key="k")
        b.temperature = None
        rec = _Recorder()
        b._client = rec
        b.chat("sys", "user")
        kw = rec.kwargs
    assert "temperature" not in kw, kw
    print("ok test_none_temperature_omits_the_field")


def test_env_blank_temp_means_omit():
    raw, prev = "", os.environ.get("BENCH_LLM_TEMP")
    os.environ["BENCH_LLM_TEMP"] = raw
    try:
        import importlib
        mod = importlib.reload(bb)
        assert mod.DEFAULT_TEMP is None, mod.DEFAULT_TEMP
        os.environ["BENCH_LLM_TEMP"] = "0.25"
        mod = importlib.reload(bb)
        assert mod.DEFAULT_TEMP == 0.25, mod.DEFAULT_TEMP
    finally:
        if prev is None:
            os.environ.pop("BENCH_LLM_TEMP", None)
        else:
            os.environ["BENCH_LLM_TEMP"] = prev
        import importlib
        importlib.reload(bb)
    print("ok test_env_blank_temp_means_omit")


def test_thinking_off_sets_extra_body():
    b = bb.Backbone(url="http://x/v1", model="m", key="k")
    b.extra_body = {"thinking": {"type": "disabled"}}
    rec = _Recorder()
    b._client = rec
    b.chat("sys", "user")
    assert rec.kwargs["extra_body"] == {"thinking": {"type": "disabled"}}
    print("ok test_thinking_off_sets_extra_body")


if __name__ == "__main__":
    test_explicit_temperature_is_sent()
    test_none_temperature_omits_the_field()
    test_env_blank_temp_means_omit()
    test_thinking_off_sets_extra_body()
    print("all backbone tests passed")
