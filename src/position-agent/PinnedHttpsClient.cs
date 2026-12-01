using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;

namespace MousseControler.PositionAgent
{
    internal sealed class BoundedHttpResponse
    {
        internal int StatusCode { get; set; }
        internal byte[] Body { get; set; }
        internal bool ConnectionClose { get; set; }
    }

    internal static class BoundedHttpResponseReader
    {
        internal static BoundedHttpResponse Read(
            Stream stream, int maximumHeaderBytes, int maximumBodyBytes,
            Action beforeRead)
        {
            if (stream == null) throw new ArgumentNullException("stream");
            if (maximumHeaderBytes < 4 || maximumBodyBytes < 0)
                throw new ArgumentOutOfRangeException("invalid HTTP response bounds");
            if (beforeRead == null) throw new ArgumentNullException("beforeRead");

            List<byte> header = new List<byte>();
            int terminator = 0;
            while (terminator < 4)
            {
                if (header.Count >= maximumHeaderBytes)
                    throw new InvalidDataException("agent receiver headers exceed limit");
                beforeRead();
                int value = stream.ReadByte();
                if (value < 0) throw new EndOfStreamException("truncated HTTP response headers");
                if (value > 0x7f) throw new InvalidDataException("HTTP response headers must be ASCII");
                header.Add((byte)value);
                byte expected = terminator == 0 || terminator == 2 ? (byte)'\r' : (byte)'\n';
                if (value == expected) terminator++;
                else terminator = value == '\r' ? 1 : 0;
            }

            string text = Encoding.ASCII.GetString(
                header.ToArray(), 0, header.Count - 4);
            string[] lines = text.Split(new[] { "\r\n" }, StringSplitOptions.None);
            if (lines.Length == 0) throw new InvalidDataException("missing HTTP status line");
            string[] status = lines[0].Split(new[] { ' ' }, 3, StringSplitOptions.None);
            int statusCode;
            if (status.Length < 2 ||
                    (status[0] != "HTTP/1.1" && status[0] != "HTTP/1.0") ||
                    !int.TryParse(status[1], NumberStyles.None, CultureInfo.InvariantCulture,
                        out statusCode) || statusCode < 100 || statusCode > 599)
                throw new InvalidDataException("invalid HTTP status line");

            Dictionary<string, string> headers = new Dictionary<string, string>(
                StringComparer.OrdinalIgnoreCase);
            for (int index = 1; index < lines.Length; index++)
            {
                string line = lines[index];
                if (line.Length == 0 || char.IsWhiteSpace(line[0]))
                    throw new InvalidDataException("invalid HTTP response header");
                int separator = line.IndexOf(':');
                if (separator <= 0)
                    throw new InvalidDataException("invalid HTTP response header");
                string name = line.Substring(0, separator);
                if (!IsToken(name) || headers.ContainsKey(name))
                    throw new InvalidDataException("duplicate or invalid HTTP response header");
                headers.Add(name, line.Substring(separator + 1).Trim());
            }
            if (headers.ContainsKey("Transfer-Encoding"))
                throw new InvalidDataException("chunked HTTP responses are not accepted");
            string contentLength;
            int bodyLength;
            if (!headers.TryGetValue("Content-Length", out contentLength) ||
                    !int.TryParse(contentLength, NumberStyles.None,
                        CultureInfo.InvariantCulture, out bodyLength) ||
                    bodyLength < 0 || bodyLength > maximumBodyBytes)
                throw new InvalidDataException("invalid or oversized HTTP response body");

            byte[] body = new byte[bodyLength];
            int offset = 0;
            while (offset < body.Length)
            {
                beforeRead();
                int count = stream.Read(body, offset, body.Length - offset);
                if (count <= 0) throw new EndOfStreamException("truncated HTTP response body");
                offset += count;
            }
            string connection;
            bool close = headers.TryGetValue("Connection", out connection)
                ? string.Equals(connection, "close", StringComparison.OrdinalIgnoreCase)
                : status[0] == "HTTP/1.0";
            return new BoundedHttpResponse {
                StatusCode = statusCode,
                Body = body,
                ConnectionClose = close,
            };
        }

        private static bool IsToken(string value)
        {
            const string separators = "()<>@,;:\\\"/[]?={} \t";
            if (string.IsNullOrEmpty(value)) return false;
            foreach (char character in value)
                if (character < 0x21 || character > 0x7e ||
                        separators.IndexOf(character) >= 0) return false;
            return true;
        }
    }

    internal sealed class PinnedHttpsClient : IDisposable
    {
        private const int MaximumHeaderBytes = 16 * 1024;
        private readonly object sync = new object();
        private readonly Uri endpoint;
        private readonly byte[] certificatePin;
        private readonly int timeoutMilliseconds;
        private TcpClient client;
        private SslStream stream;

        internal PinnedHttpsClient(
            string endpointValue, string certificateSha256, int timeoutMilliseconds)
        {
            endpoint = new Uri(endpointValue, UriKind.Absolute);
            if (endpoint.Scheme != Uri.UriSchemeHttps ||
                    !string.IsNullOrEmpty(endpoint.UserInfo))
                throw new InvalidDataException("pinned client endpoint must be HTTPS without user info");
            if (timeoutMilliseconds < 100 || timeoutMilliseconds > 5000)
                throw new ArgumentOutOfRangeException("timeoutMilliseconds");
            certificatePin = ParseHex(certificateSha256);
            if (certificatePin.Length != 32)
                throw new InvalidDataException("certificate SHA-256 must contain 64 hex characters");
            this.timeoutMilliseconds = timeoutMilliseconds;
        }

        internal string Post(
            string path, string keyId, long timestamp, long sequence,
            string signature, byte[] body, int maximumResponseBytes)
        {
            if (body == null) throw new ArgumentNullException("body");
            byte[] headers = BuildRequestHeaders(
                endpoint, path, keyId, timestamp, sequence, signature, body.Length);
            lock (sync)
            {
                Stopwatch deadline = Stopwatch.StartNew();
                try
                {
                    EnsureConnected(deadline);
                    ConfigureTimeout(deadline);
                    stream.Write(headers, 0, headers.Length);
                    stream.Write(body, 0, body.Length);
                    stream.Flush();
                    BoundedHttpResponse response = BoundedHttpResponseReader.Read(
                        stream, MaximumHeaderBytes, maximumResponseBytes,
                        delegate { ConfigureTimeout(deadline); });
                    if (response.ConnectionClose) DisposeConnection();
                    string responseBody = new UTF8Encoding(false, true).GetString(response.Body);
                    if (response.StatusCode != 202)
                        throw new IOException("agent receiver returned " + response.StatusCode);
                    return responseBody;
                }
                catch
                {
                    DisposeConnection();
                    throw;
                }
            }
        }

        internal static byte[] BuildRequestHeaders(
            Uri endpoint, string path, string keyId, long timestamp,
            long sequence, string signature, int contentLength)
        {
            if (endpoint == null) throw new ArgumentNullException("endpoint");
            if (string.IsNullOrEmpty(path) || path[0] != '/' || !IsHeaderValue(path) ||
                    path.IndexOf(' ') >= 0 || path.IndexOf('#') >= 0)
                throw new InvalidDataException("invalid HTTPS request path");
            if (!IsHeaderValue(keyId) || !IsHeaderValue(signature) ||
                    contentLength < 0)
                throw new InvalidDataException("invalid HTTPS request metadata");
            StringBuilder request = new StringBuilder();
            request.Append("POST ").Append(path).Append(" HTTP/1.1\r\n");
            request.Append("Host: ").Append(endpoint.Authority).Append("\r\n");
            request.Append("Content-Type: application/json\r\n");
            request.Append("Content-Length: ").Append(
                contentLength.ToString(CultureInfo.InvariantCulture)).Append("\r\n");
            request.Append("Connection: keep-alive\r\n");
            request.Append("X-Agent-Key: ").Append(keyId).Append("\r\n");
            request.Append("X-Timestamp: ").Append(
                timestamp.ToString(CultureInfo.InvariantCulture)).Append("\r\n");
            request.Append("X-Sequence: ").Append(
                sequence.ToString(CultureInfo.InvariantCulture)).Append("\r\n");
            request.Append("X-Signature: ").Append(signature).Append("\r\n\r\n");
            return Encoding.ASCII.GetBytes(request.ToString());
        }

        private void EnsureConnected(Stopwatch deadline)
        {
            if (client != null && client.Connected && stream != null && stream.IsAuthenticated)
                return;
            DisposeConnection();
            client = new TcpClient { NoDelay = true };
            IAsyncResult connect = client.BeginConnect(
                endpoint.DnsSafeHost, endpoint.IsDefaultPort ? 443 : endpoint.Port,
                null, null);
            try
            {
                if (!connect.AsyncWaitHandle.WaitOne(Remaining(deadline)))
                    throw new TimeoutException("agent HTTPS TCP connection timed out");
                client.EndConnect(connect);
            }
            finally { connect.AsyncWaitHandle.Close(); }

            stream = new SslStream(client.GetStream(), false, ValidateCertificate);
            IAsyncResult authenticate = stream.BeginAuthenticateAsClient(
                endpoint.DnsSafeHost, new X509CertificateCollection(),
                SslProtocols.None, false, null, null);
            try
            {
                if (!authenticate.AsyncWaitHandle.WaitOne(Remaining(deadline)))
                    throw new TimeoutException("agent HTTPS TLS handshake timed out");
                stream.EndAuthenticateAsClient(authenticate);
            }
            finally { authenticate.AsyncWaitHandle.Close(); }
            if (!stream.IsAuthenticated || !stream.IsEncrypted)
                throw new AuthenticationException("agent HTTPS TLS authentication failed");
        }

        private bool ValidateCertificate(
            object sender, X509Certificate certificate, X509Chain chain,
            SslPolicyErrors errors)
        {
            if (certificate == null) return false;
            byte[] digest;
            using (SHA256 sha = SHA256.Create())
                digest = sha.ComputeHash(certificate.GetRawCertData());
            if (digest.Length != certificatePin.Length) return false;
            int difference = 0;
            for (int index = 0; index < digest.Length; index++)
                difference |= digest[index] ^ certificatePin[index];
            Array.Clear(digest, 0, digest.Length);
            return difference == 0;
        }

        private void ConfigureTimeout(Stopwatch deadline)
        {
            int remaining = Remaining(deadline);
            stream.ReadTimeout = remaining;
            stream.WriteTimeout = remaining;
        }

        private int Remaining(Stopwatch deadline)
        {
            int remaining = timeoutMilliseconds - (int)deadline.ElapsedMilliseconds;
            if (remaining <= 0) throw new TimeoutException("agent HTTPS request timed out");
            return remaining;
        }

        private static bool IsHeaderValue(string value)
        {
            if (string.IsNullOrWhiteSpace(value)) return false;
            foreach (char character in value)
                if (character < 0x20 || character > 0x7e) return false;
            return true;
        }

        private static byte[] ParseHex(string value)
        {
            if (string.IsNullOrEmpty(value) || value.Length % 2 != 0)
                return new byte[0];
            byte[] parsed = new byte[value.Length / 2];
            for (int index = 0; index < parsed.Length; index++)
            {
                byte item;
                if (!byte.TryParse(value.Substring(index * 2, 2),
                        NumberStyles.HexNumber, CultureInfo.InvariantCulture, out item))
                    return new byte[0];
                parsed[index] = item;
            }
            return parsed;
        }

        private void DisposeConnection()
        {
            if (stream != null) { stream.Dispose(); stream = null; }
            if (client != null) { client.Close(); client = null; }
        }

        public void Dispose()
        {
            lock (sync) DisposeConnection();
            Array.Clear(certificatePin, 0, certificatePin.Length);
        }
    }
}
