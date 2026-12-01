using System;
using System.IO;
using System.Text;
using MousseControler.PositionAgent;

internal static class PinnedHttpsClientTests
{
    private static void Require(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    private static BoundedHttpResponse Parse(string value, int headers = 16384, int body = 65536)
    {
        using (MemoryStream stream = new MemoryStream(Encoding.ASCII.GetBytes(value)))
            return BoundedHttpResponseReader.Read(stream, headers, body, delegate { });
    }

    private static void MustReject(string value, string label, int headers = 16384, int body = 65536)
    {
        try { Parse(value, headers, body); }
        catch (InvalidDataException) { return; }
        catch (EndOfStreamException) { return; }
        throw new InvalidOperationException("response was not rejected: " + label);
    }

    public static int Main()
    {
        BoundedHttpResponse accepted = Parse(
            "HTTP/1.1 202 Accepted\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\n{}");
        Require(accepted.StatusCode == 202, "accepted status");
        Require(Encoding.ASCII.GetString(accepted.Body) == "{}", "accepted body");
        Require(!accepted.ConnectionClose, "keep-alive response");

        BoundedHttpResponse denied = Parse(
            "HTTP/1.1 401 Unauthorized\r\nContent-Length: 3\r\nConnection: close\r\n\r\nbad");
        Require(denied.StatusCode == 401 && denied.ConnectionClose, "denied response");

        MustReject("HTTP/1.1 202 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
            "duplicate length");
        MustReject("HTTP/1.1 202 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n",
            "chunked response");
        MustReject("HTTP/1.1 202 OK\r\nContent-Length: 4\r\n\r\nab", "truncated body");
        MustReject("HTTP/1.1 202 OK\r\nContent-Length: 5\r\n\r\n12345", "oversized body", 16384, 4);
        MustReject("HTTP/1.1 202 OK\r\nX-Long: 123456789\r\nContent-Length: 0\r\n\r\n",
            "oversized headers", 20, 1);

        Uri endpoint = new Uri("https://mini.example:8765/v1/position");
        string request = Encoding.ASCII.GetString(PinnedHttpsClient.BuildRequestHeaders(
            endpoint, "/v1/position", "key", 1, 2, new string('a', 64), 2));
        Require(request.Contains("Host: mini.example:8765\r\n"), "host header");
        Require(request.EndsWith("\r\n\r\n"), "header terminator");
        bool injectionRejected = false;
        try
        {
            PinnedHttpsClient.BuildRequestHeaders(
                endpoint, "/v1/position", "key\r\nInjected: yes", 1, 2,
                new string('a', 64), 2);
        }
        catch (InvalidDataException) { injectionRejected = true; }
        Require(injectionRejected, "header injection");

        Console.WriteLine("PINNED_HTTPS_CLIENT_TESTS_OK");
        return 0;
    }
}
