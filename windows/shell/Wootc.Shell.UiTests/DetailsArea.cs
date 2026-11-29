using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;

namespace Wootc.Shell.UiTests;

// The engine status lines (ConnectionStatus, StartupRoute, ...) and the
// engine actions (ConnectEngine, DisconnectEngine, ReadConfiguration) are in
// the window's Details area, which is closed at start. A closed area is not
// in the UI Automation tree, so a test opens it before it reads them.
internal static class DetailsArea
{
    public static void Open(AutomationElement window)
    {
        var details = window.FindFirstDescendant(cf => cf.ByAutomationId("Details"))
            ?? throw new InvalidOperationException("The Details area is absent");
        var area = details.Patterns.ExpandCollapse.Pattern;
        if (area.ExpandCollapseState.Value != ExpandCollapseState.Expanded) area.Expand();
    }
}
