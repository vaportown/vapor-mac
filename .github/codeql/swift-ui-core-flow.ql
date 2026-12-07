// The time shown next to a session is a real cross-module value on Mac and iPhone.
import swift
import codeql.swift.dataflow.DataFlow

private predicate elapsedTimeFormatter(Function fn) {
  fn.getName() = "formatElapsed(since:nowSecs:)" and fn.getFile().getRelativePath() = "Sources/VaporMacCore/AccountHelpers.swift"
}

module Config implements DataFlow::ConfigSig {
  predicate isSource(DataFlow::Node n) {
    exists(ApplyExpr call |
      call.getFile().getRelativePath().matches("Sources/VaporUI/%.swift") and
      elapsedTimeFormatter(call.getStaticTarget()) and n.asExpr() = call.getArgument(0).getExpr()
    )
  }

  predicate isSink(DataFlow::Node n) {
    exists(DeclRefExpr ref, Function fn |
      elapsedTimeFormatter(fn) and ref.getEnclosingFunction() = fn and ref.getDecl() = fn.getParam(0) and
      n.asExpr() = ref
    )
  }
}

module DisplayFlow = DataFlow::Global<Config>;
from DataFlow::Node src, DataFlow::Node dst
where DisplayFlow::flow(src, dst)
select src.getLocation().getStartLine() as callerLine, dst.getLocation().getStartLine() as calleeLine
