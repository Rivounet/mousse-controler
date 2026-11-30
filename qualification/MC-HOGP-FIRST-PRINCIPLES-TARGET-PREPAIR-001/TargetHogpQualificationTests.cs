using System;
using System.Collections.Generic;
using Probe = TargetHogpQualification;

internal static class TargetHogpQualificationTests
{
    private sealed class DisposableWitness : IDisposable
    {
        private readonly bool throwOnDispose;
        internal bool Disposed;
        internal DisposableWitness(bool throwOnDispose = false) { this.throwOnDispose = throwOnDispose; }
        public void Dispose()
        {
            Disposed = true;
            if (throwOnDispose) throw new InvalidOperationException("synthetic dispose failure");
        }
    }

    private static void Check(bool condition, string label)
    {
        if (!condition) throw new InvalidOperationException(label);
    }

    private static void Refuses(Action operation, string code)
    {
        try { operation(); }
        catch (Probe.Refusal refusal)
        {
            Check(refusal.Code == code, "unexpected refusal code");
            return;
        }
        throw new InvalidOperationException("missing refusal: " + code);
    }

    private static int Main()
    {
        Check(Probe.IsTarget("DESKTOP-NPIHO8K") && !Probe.IsTarget("MONORDINATEUR") &&
            !Probe.IsTarget("desktop-npiho8k"), "pinned host");
        var digest = Probe.Hash("synthetic-identity");
        Check(Probe.IsHash(digest) && !Probe.IsHash("synthetic-identity"), "hash-only identity");
        Refuses(() => Probe.Mode(new[] { "--pair", digest }), "arguments_invalid_or_approval_missing");
        Refuses(() => Probe.Mode(new[] { "--pair", "raw", "--approve-interactive-pairing" }),
            "arguments_invalid_or_approval_missing");
        Check(Probe.Mode(new[] { "--pair", digest, "--approve-interactive-pairing" }) == "pair" &&
            Probe.Mode(new[] { "--verify", digest }) == "verify" &&
            Probe.Mode(new[] { "--observe" }) == "observe" &&
            Probe.Mode(new[] { "--inspect-pairing-task" }) == "inspect_pairing_task", "explicit operating modes");
        Check(Probe.IsValidPnpId(new byte[] { 1, 0x5E, 0x04, 1, 0, 2, 0 }) &&
            Probe.IsValidPnpId(new byte[] { 2, 1, 0, 1, 0, 1, 0 }) &&
            !Probe.IsValidPnpId(new byte[] { 0, 1, 0, 1, 0, 1, 0 }) &&
            !Probe.IsValidPnpId(new byte[] { 1, 1, 0 }), "strict PnP ID shape");
        Check(Probe.PersistentTaskBlocksPairing(true, true, true) &&
            !Probe.PersistentTaskBlocksPairing(true, true, false) &&
            !Probe.PersistentTaskBlocksPairing(true, false, true) &&
            !Probe.PersistentTaskBlocksPairing(false, false, false), "persistent task gate");
        Probe.RequireGattServiceCounts(1, 1, 1);
        Refuses(() => Probe.RequireGattServiceCounts(0, 1, 1), "gatt_required_service_shape_unverified");
        Refuses(() => Probe.RequireGattServiceCounts(1, 0, 1), "gatt_required_service_shape_unverified");
        Refuses(() => Probe.RequireGattServiceCounts(1, 1, 0), "gatt_required_service_shape_unverified");
        Func<TimeSpan, System.Threading.Tasks.Task> immediateDelay = ignored =>
            System.Threading.Tasks.Task.CompletedTask;
        var successProbe = new Probe.GattProbe(TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(1), immediateDelay);
        Check(successProbe.WaitTask(System.Threading.Tasks.Task.FromResult(7), () => { }) == 7 &&
            successProbe.Released, "GATT probe success");

        var startCalled = false;
        var exhaustedBeforeStart = new Probe.GattProbe(TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(2),
            immediateDelay, () => TimeSpan.FromSeconds(3));
        Refuses(() => exhaustedBeforeStart.WaitTaskFactory(() =>
        {
            startCalled = true;
            return System.Threading.Tasks.Task.FromResult(1);
        }, () => { }), "gatt_diagnostic_timed_out");
        Check(!startCalled && exhaustedBeforeStart.Released,
            "exhausted budget refuses before starting a GATT operation");

        var exhaustedAfterStart = new System.Threading.Tasks.TaskCompletionSource<DisposableWitness>();
        var exhaustedWitness = new DisposableWitness();
        var cancelCalled = false;
        var exhaustedStartedProbe = new Probe.GattProbe(TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(3),
            immediateDelay, () => TimeSpan.FromSeconds(2));
        Refuses(() => exhaustedStartedProbe.WaitTask(exhaustedAfterStart.Task, () =>
        {
            cancelCalled = true;
            exhaustedAfterStart.SetResult(exhaustedWitness);
        }, item => item.Dispose()), "gatt_diagnostic_timed_out");
        Check(cancelCalled && exhaustedWitness.Disposed && exhaustedStartedProbe.Released,
            "started operation with exhausted budget is cancelled and late result disposed");

        var lateCompletion = new System.Threading.Tasks.TaskCompletionSource<DisposableWitness>();
        var lateWitness = new DisposableWitness();
        var lateProbe = new Probe.GattProbe(TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(1), immediateDelay);
        Refuses(() => lateProbe.WaitTask(lateCompletion.Task,
            () => lateCompletion.SetResult(lateWitness), item => item.Dispose()), "gatt_diagnostic_timed_out");
        Check(lateProbe.Released && lateWitness.Disposed, "late GATT result is disposed during cleanup");

        var refusedCancellation = new System.Threading.Tasks.TaskCompletionSource<DisposableWitness>();
        var refusedWitness = new DisposableWitness();
        var refusedProbe = new Probe.GattProbe(TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(1), immediateDelay);
        Refuses(() => refusedProbe.WaitTask(refusedCancellation.Task,
            () => { throw new InvalidOperationException("synthetic cancellation refusal"); },
            item => item.Dispose()), "gatt_diagnostic_timed_out");
        refusedCancellation.SetResult(refusedWitness);
        Check(!refusedProbe.Released && refusedWitness.Disposed,
            "cancellation refusal is fail-closed and late result is disposed");

        var disposeProbe = new Probe.GattProbe(TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(1), immediateDelay);
        var failingDispose = new DisposableWitness(true);
        disposeProbe.Dispose(failingDispose);
        Check(failingDispose.Disposed && !disposeProbe.Released, "dispose failure is fail-closed");

        var data = new Dictionary<string, Probe.Observation>();
        Refuses(() => Probe.SelectUnique(data), "advertisement_absent");
        var selected = new Probe.Observation();
        selected.Add(Probe.Peer, false, false);
        data.Add("radio-a", selected);
        var unrelated = new Probe.Observation();
        unrelated.Add("", true, true);
        data.Add("radio-b", unrelated);
        Refuses(() => Probe.SelectUnique(data), "advertisement_not_verified");
        selected.Add("", true, true);
        Check(Probe.SelectUnique(data) == "radio-a", "same identity joins scan response and advertisement");
        unrelated.Add(Probe.Peer, false, false);
        Refuses(() => Probe.SelectUnique(data), "advertisement_ambiguous");
        data.Remove("radio-b");
        selected.Add("different-name", false, false);
        Refuses(() => Probe.SelectUnique(data), "advertisement_not_verified");

        const string privateText = @"BTHLE\DEV_001122334455";
        var result = Probe.Serialize(new Dictionary<string, object>
        {
            { "paired_aep_sha256", Probe.Hash(privateText) },
            { "error_code", Probe.FailureCode(new InvalidOperationException(privateText)) }
        });
        Check(!result.Contains("BTHLE") && !result.Contains("001122334455") &&
            result.Contains("system_error"), "redacted JSON");
        Console.WriteLine("PASS: host, approval, hash pins, advertisement resolution, redaction");
        return 0;
    }
}
