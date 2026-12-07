/**
 * AccountHelpers is compiled into both products. Every returned value in this source
 * must belong to a callable. A combined Mac/iPhone database
 * can retain all source bytes and typed expressions while assigning a body multiple parents.
 * CodeQL expects a unique immediate parent and cannot connect these bodies to their enclosing functions.
 */
import swift
import codeql.swift.dataflow.DataFlow
import codeql.swift.generated.ParentChild

// CodeQL does not model every branch or closure return on every SDK. A straight-line
// function whose entire body returns one value gives an independent data-flow check.
private predicate directReturn(ReturnStmt s) {
  exists(Function fn, BraceStmt body |
    body = fn.getBody() and s = body.getElement(0) and
    not exists(body.getElement(1)) and s.hasResult()
  )
}

from File f
where f.getRelativePath() = "Sources/VaporMacCore/AccountHelpers.swift"
select f.getRelativePath() as source,
  count(ReturnStmt s | s.getFile() = f and s.hasResult()) as returns,
  count(ReturnStmt s | s.getFile() = f and exists(s.getResult().getEnclosingCallable())) as attached,
  count(ReturnStmt s | s.getFile() = f and directReturn(s)) as directReturns,
  count(ReturnStmt s | s.getFile() = f and directReturn(s) and exists(DataFlow::exprNode(s.getResult()))) as directInFlow,
  count(AstNode n |
    n.getFile() = f and
    exists(Element first, Element second |
      first != second and getImmediateChild(first, _) = n and getImmediateChild(second, _) = n
    )
  ) as ambiguous
