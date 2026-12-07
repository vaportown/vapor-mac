// Reading one source-built module again from a copied .swiftmodule gives each
// formal position two ParamDecls and cuts off control flow after the parameters.
import swift

private predicate owned(Function fn, string component) {
  component = ["VaporMacCore", "VaporUI", "VaporML", "VaporApp", "VaporIOS", "VaporCoreBindings"] and
  fn.getFile().getRelativePath().matches("Sources/" + component + "/%.swift") and
  exists(fn.getBody())
}

from string component
where exists(Function fn | owned(fn, component))
select component,
  count(Function fn | owned(fn, component)) as bodies,
  count(Function fn, int i | owned(fn, component) and exists(fn.getParam(i))) as positions,
  count(Function fn, int i |
    owned(fn, component) and exists(fn.getParam(i)) and count(fn.getParam(i)) > 1
  ) as duplicatePositions,
  count(Function fn | owned(fn, component) and count(fn.getSelfParam()) > 1) as duplicateSelf
