"""ONNX Runtime session creation with a measured provider policy.

Provider selection is configurable instead of hard-coded DirectML-first, so a
model that is slower on DirectML can be placed on CPU (and vice versa) without
touching worker code.

Environment variables
---------------------
``MOONLIGHT_ORT_PROVIDER``
    ``auto`` (default), ``dml``, or ``cpu``. ``auto`` uses DirectML when the
    platform exposes it and falls back to CPU otherwise. ``dml`` fails loudly
    when DirectML is unavailable instead of silently pretending.

``MOONLIGHT_ORT_MODEL_PROVIDERS``
    Optional JSON object mapping a model file name (with or without ``.onnx``)
    or stem to ``dml``/``cpu``/``auto``. Example::

        {"spade_generator": "cpu", "det_10g": "cpu"}

    More specific than the global setting, so a single model can be moved
    while the rest stay on the default. Unknown keys are ignored.

``MOONLIGHT_ORT_INTRA_OP_THREADS``
    Positive integer for intra-op parallelism; ``0``/unset keeps the runtime
    default (all physical cores).

``MOONLIGHT_ORT_GRAPH_OPT``
    ``all`` (default), ``extended``, ``basic``, or ``disabled``.

The app passes these through `WorkerManager` from the engine's settings
(``onnxProvider``, ``onnxModelProviders``, ``onnxThreads``) — see
``app/lib/infrastructure/process/worker_environment.dart``.
"""

import json
import logging
import os
from pathlib import Path

logger = logging.getLogger(__name__)

PROVIDER_ENV = "MOONLIGHT_ORT_PROVIDER"
MODEL_PROVIDER_ENV = "MOONLIGHT_ORT_MODEL_PROVIDERS"
INTRA_OP_THREADS_ENV = "MOONLIGHT_ORT_INTRA_OP_THREADS"
GRAPH_OPT_ENV = "MOONLIGHT_ORT_GRAPH_OPT"

DML = "DmlExecutionProvider"
CPU = "CPUExecutionProvider"

_VALID_POLICIES = {"auto", "dml", "cpu"}


def _normalise_key(model_key):
    if model_key is None:
        return None
    return Path(str(model_key)).stem


def _model_policies():
    raw = os.environ.get(MODEL_PROVIDER_ENV, "").strip()
    if not raw:
        return {}
    try:
        parsed = json.loads(raw)
    except ValueError:
        logger.warning(
            "Ignoring %s: value is not valid JSON (%r).",
            MODEL_PROVIDER_ENV,
            raw,
        )
        return {}
    if not isinstance(parsed, dict):
        logger.warning(
            "Ignoring %s: expected a JSON object, got %s.",
            MODEL_PROVIDER_ENV,
            type(parsed).__name__,
        )
        return {}
    policies = {}
    for key, value in parsed.items():
        policy = str(value).strip().lower()
        if policy not in _VALID_POLICIES:
            logger.warning(
                "Ignoring %s entry %r=%r: expected auto, dml, or cpu.",
                MODEL_PROVIDER_ENV,
                key,
                value,
            )
            continue
        policies[_normalise_key(key)] = policy
    return policies


def provider_policy(model_key=None):
    """Return the requested policy for a model: ``auto``, ``dml``, or ``cpu``."""
    key = _normalise_key(model_key)
    if key is not None:
        policy = _model_policies().get(key)
        if policy is not None:
            return policy
    policy = os.environ.get(PROVIDER_ENV, "auto").strip().lower()
    if policy not in _VALID_POLICIES:
        logger.warning(
            "Ignoring %s=%r: expected auto, dml, or cpu; using auto.",
            PROVIDER_ENV,
            policy,
        )
        return "auto"
    return policy


def execution_providers(model_key=None):
    """Return the ORT provider list for a model under the current policy."""
    import onnxruntime as ort

    policy = provider_policy(model_key)
    available = set(ort.get_available_providers())
    dml_available = os.name == "nt" and DML in available

    if policy == "dml" and not dml_available:
        raise RuntimeError(
            f"{PROVIDER_ENV}=dml was requested for "
            f"{_normalise_key(model_key) or 'this model'}, but this ONNX "
            "Runtime build has no DirectML provider. Use auto or cpu."
        )

    providers = []
    if policy in ("auto", "dml") and dml_available:
        providers.append(DML)
    if CPU in available:
        providers.append(CPU)
    if not providers:
        raise RuntimeError(
            "ONNX Runtime has no usable DirectML or CPU execution provider"
        )
    return providers


def providers_for_model(model_key, providers):
    """Apply the per-model policy to an explicitly supplied provider list."""
    policy = provider_policy(model_key)
    if policy == "cpu":
        return [CPU]
    if policy == "dml":
        return [DML, CPU]
    return list(providers)


def _graph_optimization_level():
    import onnxruntime as ort

    levels = {
        "all": ort.GraphOptimizationLevel.ORT_ENABLE_ALL,
        "extended": ort.GraphOptimizationLevel.ORT_ENABLE_EXTENDED,
        "basic": ort.GraphOptimizationLevel.ORT_ENABLE_BASIC,
        "disabled": ort.GraphOptimizationLevel.ORT_DISABLE_ALL,
    }
    raw = os.environ.get(GRAPH_OPT_ENV, "all").strip().lower()
    if raw not in levels:
        logger.warning(
            "Ignoring %s=%r: expected all, extended, basic, or disabled.",
            GRAPH_OPT_ENV,
            raw,
        )
        return levels["all"]
    return levels[raw]


def session_options(providers, model_key=None):
    import onnxruntime as ort

    options = ort.SessionOptions()
    if DML in providers:
        options.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        # DirectML cannot reuse a memory pattern across different shapes and
        # makes the runtime re-plan every call when it is enabled.
        options.enable_mem_pattern = False
    options.graph_optimization_level = _graph_optimization_level()

    raw_threads = os.environ.get(INTRA_OP_THREADS_ENV, "").strip()
    if raw_threads:
        try:
            threads = int(raw_threads)
        except ValueError:
            logger.warning(
                "Ignoring %s=%r: not an integer.",
                INTRA_OP_THREADS_ENV,
                raw_threads,
            )
        else:
            if threads > 0:
                options.intra_op_num_threads = threads
    return options


def _create_cpu_session(model_path, kwargs):
    import onnxruntime as ort

    return ort.InferenceSession(
        model_path,
        providers=[CPU],
        sess_options=session_options([CPU], model_path),
        **kwargs,
    )


class _SessionWithCpuFallback:
    def __init__(self, session, model_path, session_kwargs):
        self._session = session
        self._model_path = model_path
        self._session_kwargs = session_kwargs

    def __getattr__(self, name):
        return getattr(self._session, name)

    def run(self, *args, **kwargs):
        try:
            return self._session.run(*args, **kwargs)
        except Exception:
            if DML not in self._session.get_providers():
                raise
            logger.exception(
                "DirectML inference failed for ONNX model %s; retrying on CPU",
                self._model_path,
            )
            fallback_kwargs = {
                key: value
                for key, value in self._session_kwargs.items()
                if key != "provider_options"
            }
            self._session = _create_cpu_session(
                self._model_path,
                fallback_kwargs,
            )
            return self._session.run(*args, **kwargs)


def create_session(model_path, providers=None, **kwargs):
    import onnxruntime as ort

    if providers is None:
        selected_providers = execution_providers(model_path)
    else:
        selected_providers = providers_for_model(model_path, providers)

    logger.info(
        "ONNX model %s: policy=%s providers=%s",
        Path(str(model_path)).name,
        provider_policy(model_path),
        ",".join(selected_providers),
    )
    options = kwargs.pop("sess_options", None) or session_options(
        selected_providers,
        model_path,
    )
    try:
        session = ort.InferenceSession(
            model_path,
            providers=selected_providers,
            sess_options=options,
            **kwargs,
        )
    except Exception:
        if DML not in selected_providers:
            raise
        logger.exception(
            "DirectML could not initialize ONNX model %s; retrying on CPU",
            model_path,
        )
        session = _create_cpu_session(model_path, kwargs)
    return _SessionWithCpuFallback(session, model_path, kwargs)
