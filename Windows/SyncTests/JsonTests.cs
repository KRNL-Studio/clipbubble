using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;

namespace ClipBubble.SyncTests;

/// The app's own JSON (Sources/Json.cs). Tests.cs also checks it against .NET Framework's serializer, which it replaced.
static partial class Program
{
    static IEnumerable<(string, Action)> JsonTests() => new (string, Action)[]
    {
        ("JSON reads back as written, here and elsewhere", () =>
        {
            var value = new Dictionary<string, object?>
            {
                ["text"] = "a \"quoted\" \\ path/\b\f\n\r\t\u0001 <b>&'</b> \u0085\u2028\u2029 é 中 😀", ["empty"] = "", ["none"] = null,
                ["yes"] = true, ["no"] = false, ["int"] = -12, ["long"] = 5_000_000_000L, ["decimal"] = 1766620800.125m, ["double"] = 1.5e300,
                ["list"] = new object?[] { 1, "two", null, new object?[0] }, ["in"] = new Dictionary<string, object?> { ["a b"] = new Dictionary<string, object?>() },
            };
            var text = Json.Write(value);
            Check(text.All(c => c is >= ' ' and not ('<' or '\u2028')), "one line, and nothing a browser would read as a tag");
            Check(Json.Write(Json.Object(text)) == text, "the same again");
            Check(Json.Object(text)!["text"] as string == (string)value["text"]!, "text");
            Check(Json.Object(text)!["int"] is -12 && Json.Object(text)!["long"] is 5_000_000_000L && Json.Object(text)!["decimal"] is 1766620800.125m && Json.Object(text)!["double"] is 1.5e300, "numbers");
            using var other = JsonDocument.Parse(text);
            Check(other.RootElement.GetProperty("text").GetString() == (string)value["text"]!, "another reader gets the same text");
            Check(Json.Write(Json.Object(JsonSerializer.Serialize(value, new JsonSerializerOptions { WriteIndented = true }))) == text, "another writer's, indented");
            Check(Json.Write(new Dictionary<string, string> { ["x"] = "y" }) == "{\"x\":\"y\"}" && Json.Write(new[] { "a", "b" }) == "[\"a\",\"b\"]", "plain types");
            Check(Json.Object(" {\"a\":1,\"a\":2} ")!["a"] is 2, "the last of two wins");
            Check(Json.Object("") == null && Json.Object(" \n") == null && Json.Object("null") == null, "nothing there");
            Check(Json.Read("99999999999999999999") is 99999999999999999999m && Json.Read("1E+2") is 100.0 && Json.Read("-0.5") is -0.5m, "number types");
        }),

        ("JSON that isn't right is refused, however it breaks", () =>
        {
            static bool Refused(string text) { try { Json.Object(text); return false; } catch (ArgumentException) { return true; } }
            foreach (var bad in new[]
                     {
                         "{", "}", "{}}", "{} x", "[1]", "5", "\"x\"", "{\"a\"}", "{\"a\":}", "{\"a\":1,}", "{\"a\" 1}", "{a:1}", "{\"a\":[1,]}", "{\"a\":[1 2]}",
                         "{\"a\":\"x}", "{\"a\":\"\\q\"}", "{\"a\":\"\\u12\"}", "{\"a\":\"\\u12g4\"}", "{\"a\":\"\\", "{\"a\":tru}", "{\"a\":truex}", "{\"a\":-}", "{\"a\":1e999}",
                         "{\"a\":+1}", "{\"a\":1-2}", "{\"a\":NaN}", "{\"a\":1", "{\"a\":1,\"b\"", "\0",
                     })
                Check(Refused(bad), "refuses " + bad);
            static string Deep(int n) => "{\"a\":" + new string('[', n) + new string(']', n) + "}";
            Check(!Refused(Deep(60)) && Refused(Deep(100)) && Refused(Deep(1_000_000)), "too deep to be real");
            var good = Json.Write(new Dictionary<string, object?> { ["mode"] = "pair", ["v"] = 2, ["list"] = new object?[] { 1.5, null, true, "a\n😀" } });
            const string marks = "{}[]\",:\\u0e-. nt";
            var rnd = new Random(5);
            for (var n = 0; n < 20_000; n++)
            {
                var s = good.ToCharArray();
                for (var k = rnd.Next(1, 4); k > 0; k--) s[rnd.Next(s.Length)] = marks[rnd.Next(marks.Length)];
                Refused(new string(s, 0, rnd.Next(1, s.Length + 1)));   // refused or read; anything else thrown fails the test
            }
        }),
    };
}
