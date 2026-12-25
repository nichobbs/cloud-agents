//! CloudAgents.Detect.Shell: a small, forgiving reader of shell command text
//! for the behaviour rules. It is not a shell: it splits words and operators
//! (quote aware), follows command substitution, process substitution, `sh -c`
//! and heredocs fed to a shell, and never fails. Obfuscated commands are out of
//! scope (testamur docs/specs/sequence-detection.md §1: detection, not a control).
package CloudAgents.Detect.Shell

import Std.Core
import Std.Collections

/// One simple command. `words` includes leading assignments and wrappers;
/// `writes` / `reads` are redirect targets. Commands joined by `|` share
/// `pipeId`. `feeds` is the program of the command whose argument contains
/// this one (`bash <(curl x)` makes the curl feed "bash"), else "".
pub record Command {
  pub words: slice[String]
  pub writes: slice[String]
  pub reads: slice[String]
  pub pipeId: Int
  pub feeds: String
}

val maxDepth: Int = 4

val maxWords: Int = 2000

val maxWordChars: Int = 4096

/// Text longer than this is read only up to here.
pub func maxCommandChars(): Int {
  return 100000
}

func isSpace(c: in String): Bool {
  return c == " " or c == "\t" or c == "\r"
}

/// The last path segment of a program name (`/usr/bin/curl` is `curl`).
pub func baseName(path: in String): String {
  val n = path.length.toInt()
  var i = n - 1
  while i >= 0 {
    if path.substring(i, 1) == "/" {
      return path.substring(i + 1, n - i - 1)
    }
    i = i - 1
  }
  return path
}

func isAssignment(w: in String): Bool {
  val n = w.length.toInt()
  var i = 0
  while i < n {
    val c = w.substring(i, 1)
    if c == "=" {
      return i > 0
    }
    if not "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_".contains(c) {
      return false
    }
    i = i + 1
  }
  return false
}

func isWrapper(w: in String): Bool {
  return w == "sudo" or w == "nohup" or w == "time" or w == "timeout" or w == "xargs" or w == "stdbuf" or w == "nice" or
    w == "command" or
    w == "exec" or
    w == "then" or
    w == "do" or
    w == "else" or
    w == "elif" or
    w == "if" or
    w == "while" or
    w == "until" or
    w == "!" or
    w == "{" or
    w == "setsid" or
    w == "env"
}

func isNumberish(w: in String): Bool {
  return w.length.toInt() > 0 and "0123456789".contains(w.substring(0, 1))
}

func wrapperTakesValue(wrapper: in String, flag: in String): Bool {
  if wrapper == "sudo" {
    return flag == "-u" or flag == "-g" or flag == "-h" or flag == "-p" or flag == "-C"
  }
  if wrapper == "timeout" {
    return flag == "-s" or flag == "-k"
  }
  if wrapper == "env" {
    return flag == "-u"
  }
  return wrapper == "nice" and flag == "-n"
}

/// The index of the program word, skipping assignments, wrappers and their
/// flags; -1 when there is none. A bare `env` is itself the program.
pub func programIndex(words: in slice[String]): Int {
  val n = words.length.toInt()
  var i = 0
  var wrapped = false
  var envAt = -1
  var wrapper = ""
  while i < n {
    val w = words[i]
    val b = baseName(w)
    if wrapped and wrapperTakesValue(wrapper, w) {
      i = i + 2
    } else if isAssignment(w) or (wrapped and (w.startsWith("-") or isNumberish(w))) {
      i = i + 1
    } else if isWrapper(b) {
      wrapped = true
      wrapper = b
      if b == "env" {
        envAt = i
      }
      i = i + 1
    } else {
      return i
    }
  }
  return envAt
}

/// The program's base name, or "".
pub func programOf(words: in slice[String]): String {
  val at = programIndex(words)
  if at < 0 {
    return ""
  }
  return baseName(words[at])
}

/// The words after the program.
pub func argsOf(words: in slice[String]): slice[String] {
  var acc: slice[String] = []
  val at = programIndex(words)
  if at < 0 {
    return acc
  }
  var i = at + 1
  while i < words.length.toInt() {
    acc = acc.append(words[i])
    i = i + 1
  }
  return acc
}

pub func isShellProgram(p: in String): Bool {
  return p == "sh" or p == "bash" or p == "zsh" or p == "dash" or p == "ksh"
}

// The offset of the matching ")" for the "(" just before `from`, or the end.
func closingParen(s: in String, from: in Int): Int {
  val n = s.length.toInt()
  var depth = 1
  var quote = ""
  var i = from
  while i < n {
    val c = s.substring(i, 1)
    if quote != "" {
      if c == quote {
        quote = ""
      } else if c == "\\" and quote == "\"" {
        i = i + 1
      }
    } else if c == "'" or c == "\"" {
      quote = c
    } else if c == "\\" {
      i = i + 1
    } else if c == "(" {
      depth = depth + 1
    } else if c == ")" {
      depth = depth - 1
      if depth == 0 {
        return i
      }
    }
    i = i + 1
  }
  return n
}

func closingChar(s: in String, from: in Int, ch: in String): Int {
  val n = s.length.toInt()
  var i = from
  while i < n {
    val c = s.substring(i, 1)
    if c == "\\" {
      i = i + 1
    } else if c == ch {
      return i
    }
    i = i + 1
  }
  return n
}

func lineEnd(s: in String, from: in Int): Int {
  val n = s.length.toInt()
  var i = from
  while i < n and s.substring(i, 1) != "\n" {
    i = i + 1
  }
  return i
}

func slicePart(s: in String, from: in Int, to: in Int): String {
  val n = s.length.toInt()
  if from >= n or to <= from {
    return ""
  }
  val stop = if to > n { n } else { to }
  return s.substring(from, stop - from)
}

/// Every simple command in `text`, nested ones included.
pub func parse(text: in String): slice[Command] {
  val capped = if text.length.toInt() > maxCommandChars() { text.substring(0, maxCommandChars()) } else { text }
  val acc: List[Command] = newList()
  parseInto(acc, capped, "", 0)
  return acc.toArray()
}

// What a substitution inside a command feeds: the program when the text becomes
// code (`eval`, `source`, `bash <(..)`, `sh -c "$(..)"`), not when it is data.
func fedBy(program: in String, args: in slice[String], outer: in String): String {
  if program.length.toInt() == 0 {
    return outer
  }
  if program == "eval" or program == "source" or program == "." {
    return program
  }
  var i = 0
  while i < args.length.toInt() {
    val a = args[i]
    if a == "-c" or a == "-e" or (isShellProgram(program) and a.startsWith("-") and a.endsWith("c")) {
      return if i + 1 < args.length.toInt() and args[i + 1].contains("$(") { program } else { "" }
    }
    if not a.startsWith("-") {
      return if a.startsWith("$(") { program } else { "" }
    }
    i = i + 1
  }
  return program
}

// The mutable state of one scan.
ref record Scan {
  var words: slice[String]
  var writes: slice[String]
  var reads: slice[String]
  var word: String
  var hasWord: Bool
  var redirect: String
  var pipeId: Int
  var heredocs: slice[String]
  var heredocShell: slice[Bool]
  var afterPipe: Bool
  var nested: slice[String]
}

func endWord(sc: in Scan): Unit {
  if sc.hasWord and sc.words.length.toInt() < maxWords {
    if sc.redirect == ">" {
      sc.writes = sc.writes.append(sc.word)
    } else if sc.redirect == "<" {
      sc.reads = sc.reads.append(sc.word)
    } else if sc.redirect == "<<" {
      sc.heredocs = sc.heredocs.append(sc.word)
      sc.heredocShell = sc.heredocShell.append(isShellProgram(programOf(sc.words)))
    } else {
      sc.words = sc.words.append(sc.word)
    }
    sc.redirect = ""
  }
  sc.word = ""
  sc.hasWord = false
}

func endCommand(acc: in List[Command], sc: in Scan, feeds: in String, depth: in Int, piped: in Bool): Unit {
  endWord(sc)
  val program = programOf(sc.words)
  if sc.words.length.toInt() > 0 {
    sc.afterPipe = false
  }
  if sc.words.length.toInt() > 0 or sc.writes.length.toInt() > 0 or sc.reads.length.toInt() > 0 {
    acc.add(
      Command(words = sc.words, writes = sc.writes, reads = sc.reads, pipeId = sc.pipeId + depth * 100000, feeds = feeds)
    )
  }
  // Substitutions found in this command's words feed its program.
  var i = 0
  while i < sc.nested.length.toInt() {
    if depth < maxDepth {
      parseInto(acc, sc.nested[i], fedBy(program, argsOf(sc.words), feeds), depth + 1)
    }
    i = i + 1
  }
  // `sh -c "<script>"` and `eval "<script>"`.
  val args = argsOf(sc.words)
  if depth < maxDepth {
    if isShellProgram(program) {
      var a = 0
      while a + 1 < args.length.toInt() {
        if args[a].startsWith("-") and args[a].endsWith("c") {
          parseInto(acc, args[a + 1], feeds, depth + 1)
        }
        a = a + 1
      }
    } else if program == "eval" {
      var a = 0
      while a < args.length.toInt() {
        parseInto(acc, args[a], "eval", depth + 1)
        a = a + 1
      }
    }
  }
  sc.words = []
  sc.writes = []
  sc.reads = []
  sc.nested = []
  sc.redirect = ""
  // `a |\n b` and `(a) | b`: an empty command after a pipe does not end it.
  val empty = program.length.toInt() == 0
  if piped {
    sc.afterPipe = true
  } else if not (empty and sc.afterPipe) {
    sc.pipeId = sc.pipeId + 1
    sc.afterPipe = false
  }
}

func parseInto(acc: in List[Command], text: in String, feeds: in String, depth: in Int): Unit {
  val sc = Scan(
    words = [],
    writes = [],
    reads = [],
    word = "",
    hasWord = false,
    redirect = "",
    pipeId = 0,
    heredocs = [],
    heredocShell = [],
    afterPipe = false,
    nested = []
  )
  val n = text.length.toInt()
  var i = 0
  while i < n {
    val c = text.substring(i, 1)
    val next = if i + 1 < n { text.substring(i + 1, 1) } else { "" }
    if c == "(" and next == "(" and not sc.hasWord {
      // Arithmetic: `<<` inside is a shift, not a heredoc.
      i = closingParen(text, i + 1) + 1
    } else if c == "$" and next == "(" and i + 2 < n and text.substring(i + 2, 1) == "(" {
      sc.word = sc.word + "$n"
      sc.hasWord = true
      i = closingParen(text, i + 2) + 1
    } else if (c == "'" or c == "\"") and closingChar(text, i + 1, c) >= n {
      // An unterminated quote (redaction can eat one): read on as if unquoted.
      i = i + 1
    } else if c == "'" {
      val stop = closingChar(text, i + 1, "'")
      sc.word = sc.word + slicePart(text, i + 1, stop)
      sc.hasWord = true
      i = stop + 1
    } else if c == "\"" {
      // Double quotes: keep the text, but follow $( ) and backticks inside.
      var j = i + 1
      var start = j
      var done = false
      while j < n and not done {
        val d = text.substring(j, 1)
        if d == "\\" {
          j = j + 2
        } else if d == "\"" {
          done = true
        } else if d == "$" and j + 1 < n and text.substring(j + 1, 1) == "(" {
          val stop = closingParen(text, j + 2)
          sc.nested = sc.nested.append(slicePart(text, j + 2, stop))
          j = stop + 1
        } else if d == "`" {
          val stop = closingChar(text, j + 1, "`")
          sc.nested = sc.nested.append(slicePart(text, j + 1, stop))
          j = stop + 1
        } else {
          j = j + 1
        }
      }
      sc.word = sc.word + slicePart(text, start, j)
      sc.hasWord = true
      i = j + 1
    } else if c == "\\" {
      if next == "\n" {
        i = i + 2
      } else {
        sc.word = sc.word + next
        sc.hasWord = true
        i = i + 2
      }
    } else if (c == "$" or c == "<" or c == ">") and next == "(" {
      val stop = closingParen(text, i + 2)
      sc.nested = sc.nested.append(slicePart(text, i + 2, stop))
      sc.word = sc.word + "$()"
      sc.hasWord = true
      i = stop + 1
    } else if c == "`" {
      val stop = closingChar(text, i + 1, "`")
      sc.nested = sc.nested.append(slicePart(text, i + 1, stop))
      sc.word = sc.word + "$()"
      sc.hasWord = true
      i = stop + 1
    } else if isSpace(c) {
      endWord(sc)
      i = i + 1
    } else if c == "#" and not sc.hasWord {
      i = lineEnd(text, i)
    } else if c == "|" {
      if next == "|" {
        endCommand(acc, sc, feeds, depth, false)
        i = i + 2
      } else {
        endCommand(acc, sc, feeds, depth, true)
        i = i + (if next == "&" { 2 } else { 1 })
      }
    } else if c == "&" and next == ">" {
      endWord(sc)
      sc.redirect = ">"
      i = i + 2
    } else if c == ")" {
      var j = i + 1
      while j < n and isSpace(text.substring(j, 1)) {
        j = j + 1
      }
      // `(curl x) | sh`: the subshell's output is piped on.
      endCommand(acc, sc, feeds, depth, j < n and text.substring(j, 1) == "|")
      i = i + 1
    } else if c == ";" or c == "&" or c == "(" {
      endCommand(acc, sc, feeds, depth, false)
      i = i + 1
    } else if c == "\n" {
      endWord(sc)
      val shellFed = isShellProgram(programOf(sc.words))
      val pending = sc.heredocs
      val shells = sc.heredocShell
      sc.heredocs = []
      sc.heredocShell = []
      endCommand(acc, sc, feeds, depth, false)
      i = i + 1
      // Heredoc bodies follow the line: data, unless a shell reads them.
      var h = 0
      while h < pending.length.toInt() {
        val start = i
        var stop = n
        var after = n
        var j = i
        while j < n {
          val e = lineEnd(text, j)
          if slicePart(text, j, e).trim() == pending[h] {
            stop = j
            after = e + 1
            j = n
          } else {
            j = e + 1
          }
        }
        if stop < n and (shellFed or shells[h]) and depth < maxDepth {
          parseInto(acc, slicePart(text, start, stop), feeds, depth + 1)
        }
        // No terminator: not a heredoc after all, so keep reading commands.
        if stop < n {
          i = after
        }
        h = h + 1
      }
    } else if c == ">" {
      // "2>file": the digit is a descriptor, not a word.
      if sc.word == "1" or sc.word == "2" {
        sc.word = ""
        sc.hasWord = false
      }
      endWord(sc)
      val after = if i + 2 < n { text.substring(i + 2, 1) } else { "" }
      if next == "&" and (after == "-" or "0123456789".contains(after)) {
        i = i + 3
      } else if next == "&" {
        sc.redirect = ">"
        i = i + 2
      } else {
        sc.redirect = ">"
        i = i + (if next == ">" { 2 } else { 1 })
      }
    } else if c == "<" {
      endWord(sc)
      if next == "<" and i + 2 < n and text.substring(i + 2, 1) == "<" {
        // Here-string: the next word is an ordinary argument.
        i = i + 3
      } else if next == "<" {
        sc.redirect = "<<"
        i = i + 2
        if i < n and text.substring(i, 1) == "-" {
          i = i + 1
        }
      } else {
        sc.redirect = "<"
        i = i + 1
      }
    } else {
      if sc.word.length.toInt() < maxWordChars {
        sc.word = sc.word + c
      }
      sc.hasWord = true
      i = i + 1
    }
  }
  endCommand(acc, sc, feeds, depth, false)
}
