using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Text;

namespace ClipBubble;

/// Reads and writes JSON. The serializer in .NET Framework loads all of ASP.NET first, which made every start slower
/// just to read a few small files. This writes the same bytes and gives values the same types.
static class Json
{
    const int MaxDepth = 64;

    /// The object in `text`, or null when there's nothing in it or just `null`. Anything else is an ArgumentException.
    public static Dictionary<string, object?>? Object(string text) => Read(text) switch
    {
        null => null,
        Dictionary<string, object?> o => o,
        _ => throw new ArgumentException("This JSON isn't an object."),
    };

    /// A string, a bool, null, an object?[], a Dictionary, or a number as the first of int, long, decimal and double
    /// that holds it.
    public static object? Read(string text)
    {
        var at = 0;
        Skip(text, ref at);
        if (at == text.Length) return null;
        var value = Value(text, ref at, 0);
        Skip(text, ref at);
        return at == text.Length ? value : throw Bad(at);
    }

    static ArgumentException Bad(int at) => new($"Invalid JSON at character {at}.");

    static void Skip(string s, ref int at) { while (at < s.Length && char.IsWhiteSpace(s[at])) at++; }

    /// The next character that isn't a space, without taking it.
    static char Next(string s, ref int at)
    {
        Skip(s, ref at);
        return at < s.Length ? s[at] : throw Bad(at);
    }

    static object? Value(string s, ref int at, int depth)
    {
        switch (Next(s, ref at))
        {
            case '"': return Text(s, ref at);
            case '{':
            {
                if (depth == MaxDepth) throw Bad(at);
                var o = new Dictionary<string, object?>();
                at++;
                if (Next(s, ref at) == '}') { at++; return o; }
                while (true)
                {
                    if (Next(s, ref at) != '"') throw Bad(at);
                    var key = Text(s, ref at);
                    if (Next(s, ref at) != ':') throw Bad(at);
                    at++;
                    o[key] = Value(s, ref at, depth + 1);
                    if (More(s, ref at, '}')) return o;
                }
            }
            case '[':
            {
                if (depth == MaxDepth) throw Bad(at);
                var a = new List<object?>();
                at++;
                if (Next(s, ref at) == ']') { at++; return a.ToArray(); }
                while (true)
                {
                    a.Add(Value(s, ref at, depth + 1));
                    if (More(s, ref at, ']')) return a.ToArray();
                }
            }
            case 't': return Word(s, ref at, "true", true);
            case 'f': return Word(s, ref at, "false", false);
            case 'n': return Word(s, ref at, "null", null);
            default: return Number(s, ref at);
        }
    }

    /// Takes the comma before another value, or the end. True at the end.
    static bool More(string s, ref int at, char end)
    {
        var c = Next(s, ref at);
        if (c != end && c != ',') throw Bad(at);
        at++;
        return c == end;
    }

    static object? Word(string s, ref int at, string word, object? value)
    {
        if (string.CompareOrdinal(s, at, word, 0, word.Length) != 0) throw Bad(at);
        at += word.Length;
        return value;
    }

    static object Number(string s, ref int at)
    {
        var start = at;
        while (at < s.Length && s[at] is >= '0' and <= '9' or '-' or '+' or '.' or 'e' or 'E') at++;
        var n = s.Substring(start, at - start);
        if (n.Length == 0 || n[0] is not ('-' or >= '0' and <= '9')) throw Bad(start);
        var culture = CultureInfo.InvariantCulture;
        if (int.TryParse(n, NumberStyles.AllowLeadingSign, culture, out var i)) return i;
        if (long.TryParse(n, NumberStyles.AllowLeadingSign, culture, out var l)) return l;
        if (decimal.TryParse(n, NumberStyles.AllowLeadingSign | NumberStyles.AllowDecimalPoint, culture, out var m)) return m;
        return double.TryParse(n, NumberStyles.Float, culture, out var d) && !double.IsInfinity(d) ? d : throw Bad(start);
    }

    static string Text(string s, ref int at)
    {
        var start = ++at;
        StringBuilder? made = null;   // only for a text with escapes; most have none
        for (; at < s.Length; at++)
        {
            if (s[at] == '"')
            {
                var rest = at++ - start;
                return made == null ? s.Substring(start, rest) : made.Append(s, start, rest).ToString();
            }
            if (s[at] != '\\') continue;
            (made ??= new()).Append(s, start, at - start);
            if (++at == s.Length) break;
            switch (s[at])
            {
                case '"' or '\\' or '/' or '\'': made.Append(s[at]); break;
                case 'b': made.Append('\b'); break;
                case 'f': made.Append('\f'); break;
                case 'n': made.Append('\n'); break;
                case 'r': made.Append('\r'); break;
                case 't': made.Append('\t'); break;
                case 'u' when at + 4 < s.Length && ushort.TryParse(s.Substring(at + 1, 4), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out var c):
                    made.Append((char)c);
                    at += 4;
                    break;
                default: throw Bad(at);
            }
            start = at + 1;
        }
        throw Bad(at);
    }

    public static string Write(object? value)
    {
        var to = new StringBuilder();
        Write(to, value);
        return to.ToString();
    }

    static void Write(StringBuilder to, object? value)
    {
        switch (value)
        {
            case null: to.Append("null"); break;
            case bool b: to.Append(b ? "true" : "false"); break;
            case string s: Write(to, s); break;
            case int or long or decimal: to.Append(((IFormattable)value).ToString(null, CultureInfo.InvariantCulture)); break;
            case double d when !double.IsNaN(d) && !double.IsInfinity(d): to.Append(d.ToString("r", CultureInfo.InvariantCulture)); break;
            case IDictionary o:
                to.Append('{');
                var first = true;
                foreach (DictionaryEntry p in o)
                {
                    if (!first) to.Append(',');
                    first = false;
                    Write(to, (string)p.Key);
                    to.Append(':');
                    Write(to, p.Value);
                }
                to.Append('}');
                break;
            case IEnumerable a:
                to.Append('[');
                var none = true;
                foreach (var item in a)
                {
                    if (!none) to.Append(',');
                    none = false;
                    Write(to, item);
                }
                to.Append(']');
                break;
            default: throw new ArgumentException($"JSON has no {value.GetType().Name}.");
        }
    }

    static void Write(StringBuilder to, string s)
    {
        to.Append('"');
        var start = 0;
        for (var i = 0; i < s.Length; i++)
        {
            // JSON itself doesn't need the last seven, but what was sent and saved always had them this way.
            if (s[i] is not (< ' ' or '"' or '\\' or '\'' or '<' or '>' or '&' or '\u0085' or '\u2028' or '\u2029')) continue;
            to.Append(s, start, i - start);
            start = i + 1;
            to.Append(s[i] switch
            {
                '"' => "\\\"", '\\' => "\\\\", '\b' => "\\b", '\f' => "\\f", '\n' => "\\n", '\r' => "\\r", '\t' => "\\t",
                _ => "\\u" + ((int)s[i]).ToString("x4", CultureInfo.InvariantCulture),
            });
        }
        to.Append(s, start, s.Length - start).Append('"');
    }
}
