"""Offline conversion checks. Only NumPy is required, no models or audio."""
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import numpy as np


with patch.dict(sys.modules, {
    name: MagicMock() for name in (
        "torch", "torch.nn", "coremltools", "coremltools.proto",
        "coremltools.optimize", "coremltools.optimize.coreml",
    )
}), patch.object(sys, "path", sys.path.copy()):
    import beat_this_common as common
    import convert_beat_this as converter
    import parity_beat_this as parity


def feature(name, shape=(1, 1500), dtype=65568):
    array = SimpleNamespace(shape=shape, dataType=dtype)
    return SimpleNamespace(name=name, type=SimpleNamespace(multiArrayType=array))


class ConversionTests(unittest.TestCase):
    def setUp(self):
        self.inputs = [feature("spectrogram", (1, 1500, 128))]
        self.outputs = [feature("beat"), feature("downbeat")]
        self.example = np.zeros((1, 1500, 128), dtype=np.float32)
        self.expected = {
            "beat": np.zeros((1, 1500), dtype=np.float32),
            "downbeat": np.ones((1, 1500), dtype=np.float32),
        }
        self.model = MagicMock()
        self.model.get_spec.return_value.description = SimpleNamespace(
            input=self.inputs, output=self.outputs
        )
        self.model.predict.return_value = self.expected

    def test_runtime_checked_before_cache_or_filesystem_access(self):
        for version in ("", "14.7.1"):
            with self.subTest(version=version), patch.object(
                common.platform, "mac_ver", return_value=(version, (), "")
            ), self.assertRaisesRegex(SystemExit, "macOS 15"):
                converter.convert(SimpleNamespace())
        for version in ("15.0", "26.1"):
            with self.subTest(version=version), patch.object(
                common.platform, "mac_ver", return_value=(version, (), "")
            ):
                common.require_prediction_runtime()
                with self.assertRaisesRegex(SystemExit, "finite"):
                    converter.convert(SimpleNamespace(min_parity_db=float("nan")))

    def test_model_feature_names_types_and_shapes(self):
        common.validate_coreml_model(self.model)
        self.outputs.reverse()
        common.validate_coreml_model(self.model)
        for invalid in (
            [], [feature("beat")], [feature("beat"), feature("beat")],
            [feature("beat"), feature("wrong")],
            [feature("beat", (1500,)), feature("downbeat")],
            [feature("beat", dtype=65552), feature("downbeat")],
        ):
            self.outputs[:] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                common.validate_coreml_model(self.model)
        self.outputs[:] = [feature("beat", ()), feature("downbeat", ())]
        common.validate_coreml_model(self.model)
        self.inputs.append(feature("extra"))
        with self.assertRaises(ValueError):
            common.validate_coreml_model(self.model)

    def test_actual_prediction_must_match_contract(self):
        self.assertIs(common.predict_coreml(self.model, self.example), self.expected)
        values = self.expected["beat"]
        for invalid in (
            values[0], values[:, :-1], values.astype(np.float16),
            np.full_like(values, np.inf), np.full_like(values, np.nan),
        ):
            with self.subTest(shape=invalid.shape, dtype=invalid.dtype), self.assertRaises(ValueError):
                self.model.predict.return_value = dict(self.expected, beat=invalid)
                common.predict_coreml(self.model, self.example)
        self.model.reset_mock()
        self.example[0, 0, 0] = np.nan
        with self.assertRaises(ValueError):
            common.predict_coreml(self.model, self.example)
        self.model.predict.assert_not_called()

    def test_archive_replaced_only_after_successful_prediction(self):
        def fake_aa(args, check):
            self.assertTrue(check)
            if args[1] == "archive":
                Path(args[-1]).write_bytes(b"replacement")
            else:
                self.assertEqual(args[1], "extract")
                (Path(args[-1]) / converter.MODEL_NAME).mkdir()

        with tempfile.TemporaryDirectory() as directory, \
                patch.object(converter.shutil, "which", return_value="aa"), \
                patch.object(converter.subprocess, "run", side_effect=fake_aa), \
                patch.object(converter, "normalize_package"), \
                patch.object(converter.ct.models, "MLModel", return_value=self.model):
            root = Path(directory)
            package = root / converter.MODEL_NAME
            package.mkdir()
            archive = root / converter.ARCHIVE_NAME
            archive.write_bytes(b"previous")
            for name in ("_archive_root", "_archive_verify"):
                (root / name).mkdir()
                (root / name / "keep").write_bytes(b"unrelated")
            existing = set(root.iterdir())
            self.model.predict.return_value = dict(self.expected, beat=self.expected["downbeat"])
            with self.assertRaisesRegex(SystemExit, "beat differs"):
                converter.write_verified_archive(archive, package, self.example, self.expected)
            self.assertEqual(archive.read_bytes(), b"previous")
            self.model.predict.return_value = self.expected
            converter.write_verified_archive(archive, package, self.example, self.expected)
            self.assertEqual(archive.read_bytes(), b"replacement")
            self.assertEqual(set(root.iterdir()), existing)
            for name in ("_archive_root", "_archive_verify"):
                self.assertEqual((root / name / "keep").read_bytes(), b"unrelated")


class ParityTests(unittest.TestCase):
    def test_empty_parity_job_stops_before_fetching_anything(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(common, "require_prediction_runtime"), \
                patch.object(common, "ensure_checkpoint") as fetch:
            with self.assertRaisesRegex(SystemExit, "no mel dumps"):
                parity.main([
                    "--mels", directory, "--out", directory, "--coreml-dir", directory,
                    "--onnx", "unused", "--rten-cli", "unused",
                ])
            fetch.assert_not_called()

    def test_identical_plans_produce_valid_json(self):
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory) / "parity.json"
            values = np.ones(1500, dtype=np.float32)
            scores = {"beat": {"snr_db": common.snr_db(values, values)}}
            text = common.write_json(report, scores)
            self.assertEqual(json.loads(text, parse_constant=self.fail)["beat"]["snr_db"], "Infinity")
            with self.assertRaises(ValueError):
                common.write_json(report, {"snr_db": float("nan")})
            self.assertEqual(report.read_text().strip(), text)

    def test_invalid_mel_values_are_rejected_before_inference(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "test.bin"
            values = np.zeros(128, dtype="<f4")
            values[3] = np.inf
            path.write_bytes((1).to_bytes(4, "little") + values.tobytes())
            with self.assertRaisesRegex(ValueError, "non-finite"):
                common.read_mel(path)

    def test_snr_rejects_broadcast_and_nonfinite_values(self):
        ref = np.ones(2)
        self.assertEqual(common.snr_db(ref, ref), float("inf"))
        for invalid in (ref[:1], [0.0, np.nan], [np.inf, 0.0]):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                common.snr_db(ref, invalid)

    def test_peak_at_first_two_frames_matches_rust_rounding(self):
        self.assertEqual(common.pick_peaks(np.array([1.0, 1.0, 0.0])), [0.5])

    def test_chunk_boundaries_keep_each_frame_once(self):
        for frames in (1500, 1501, 1512, 2987, 2988, 2989, 4464, 4477):
            values = np.arange(frames, dtype=np.float32)
            for plan in (common.chunk_beat_rs, common.chunk_right_aligned):
                with self.subTest(frames=frames, plan=plan.__name__):
                    chunks = list(plan(frames))
                    outputs = [
                        (values[s : s + n], -values[s : s + n]) for s, n, _, _ in chunks
                    ]
                    beat, downbeat = parity.aggregate_chunks(outputs, chunks, frames)
                    np.testing.assert_array_equal(beat, values)
                    np.testing.assert_array_equal(downbeat, -values)
                    with self.assertRaises(ValueError):
                        parity.aggregate_chunks(outputs[:-1], chunks, frames)


if __name__ == "__main__":
    unittest.main()
