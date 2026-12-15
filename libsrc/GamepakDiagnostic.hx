package;

/** An error or warning about a project's code, found while building it. */
typedef GamepakDiagnostic = {
    /** The file, as an absolute path. */
    var path: String;
    /** 1-based. */
    var line: Int;
    /** 1-based. */
    var column: Int;
    var message: String;
    /** "error" or "warning". */
    var severity: String;
    /** What found it, e.g. "moontalk". */
    var source: String;
}
