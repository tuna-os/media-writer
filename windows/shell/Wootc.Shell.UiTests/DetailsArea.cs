using FlaUI.Core.AutomationElements;
using FlaUI.Core.Definitions;

namespace Wootc.Shell.UiTests;

// The engine status lines (ConnectionStatus, StartupRoute, ...) and the
// engine actions (ConnectEngine, DisconnectEngine, ReadConfiguration) are in
// the window's Details area, which is closed at start. A closed area is not
// in the UI Automation tree, so a test opens it before it reads them.
internal static class DetailsArea
{
    // Expand returns before the area's content is in the tree: wait for
    // ConnectionStatus, the first line of the area.
    public static async Task OpenAsync(AutomationElement window)
    {
        var details = window.FindFirstDescendant(cf => cf.ByAutomationId("Details"))
            ?? throw new InvalidOperationException("The Details area is absent");
        var area = details.Patterns.ExpandCollapse.Pattern;
        if (area.ExpandCollapseState.Value != ExpandCollapseState.Expanded) area.Expand();
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        while (window.FindFirstDescendant(cf => cf.ByAutomationId("ConnectionStatus")) is null)
        {
            if (deadline.IsCancellationRequested)
                throw new InvalidOperationException($"The Details area did not open; state={area.ExpandCollapseState.ValueOrDefault}");
            await Task.Delay(100);
        }
    }

    // The text of a TextBlock. WinUI reports no Name for an empty TextBlock,
    // and FlaUI then throws; this returns "" instead.
    public static string Text(AutomationElement window, string id) =>
        window.FindFirstDescendant(cf => cf.ByAutomationId(id))?.Properties.Name.ValueOrDefault ?? "";

    // The Details area's expand state, as UI Automation reports it.
    public static ExpandCollapseState State(AutomationElement window) =>
        window.FindFirstDescendant(cf => cf.ByAutomationId("Details"))?.Patterns.ExpandCollapse.PatternOrDefault?.ExpandCollapseState.ValueOrDefault
            ?? throw new InvalidOperationException("The Details area is absent");
}
