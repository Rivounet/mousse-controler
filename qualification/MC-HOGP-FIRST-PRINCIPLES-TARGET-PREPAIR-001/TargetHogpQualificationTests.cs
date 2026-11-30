using System;
using System.Collections.Generic;
using Probe = TargetHogpQualification;

internal static class TargetHogpQualificationTests
{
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
            Probe.Mode(new[] { "--observe" }) == "observe", "explicit operating modes");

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
