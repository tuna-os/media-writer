using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;
using FlaUI.Core;
using FlaUI.Core.AutomationElements;
using FlaUI.UIA3;
using Xunit;

namespace Wootc.Shell.UiTests;

public sealed class InstalledPreviewTests
{
    [Fact]
    public async Task ActualInstalledPreviewBrandAndAuthenticatedStartup()
    {
        string executable = Environment.GetEnvironmentVariable("WOOTC_NATIVE_INSTALLED_EXE")
            ?? throw new InvalidOperationException("Actual installed preview path required");
        string brandSource = Environment.GetEnvironmentVariable("WOOTC_NATIVE_BRAND_SOURCE")
            ?? throw new InvalidOperationException("Selected immutable source brand required");
        using var brand = JsonDocument.Parse(File.ReadAllBytes(brandSource));
        string product = brand.RootElement.GetProperty("productName").GetString()!;
        string distribution = brand.RootElement.GetProperty("name").GetString()!;
        Assert.True(File.Exists(Path.Combine(Path.GetDirectoryName(executable)!, "native-package.json")));
        Assert.StartsWith(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles) + Path.DirectorySeparatorChar, executable, StringComparison.OrdinalIgnoreCase);
        using var automation = new UIA3Automation();
        var launch = new ProcessStartInfo(executable) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(executable)! };
        launch.Environment["WOOTC_NATIVE_PREVIEW_INPUT_OBSERVATION"]="1";
        using var process = Process.Start(launch)
            ?? throw new InvalidOperationException("Installed shell did not start");
        _ = process.Handle;
        using var application = Application.Attach(process.Id);
        try
        {
            var window = application.GetMainWindow(automation, TimeSpan.FromSeconds(30));
            Assert.NotNull(window);
            AutomationElement Find(string id) => window.FindFirstDescendant(cf => cf.ByAutomationId(id)) ?? throw new InvalidOperationException($"Installed preview element {id} absent");
            Assert.Equal(product + " — Preview", window.Title);
            Assert.Equal(product, Find("ProductName").Name);
            Assert.Equal(distribution, Find("DistributionName").Name);
            Assert.Contains("changes nothing until you confirm", Find("PreviewStatus").Name);
            // Native brand assets come from the same source brand directory.
            var root = brand.RootElement;
            bool palette = root.TryGetProperty("accent", out _) || root.TryGetProperty("background", out _);
            Assert.Equal(palette ? "Palette: brand" : "Palette: system", Find("ProductName").Properties.HelpText.ValueOrDefault);
            string sourceLogo = Path.Combine(Path.GetDirectoryName(brandSource)!, "logo.svg");
            string installedLogo = Path.Combine(Path.GetDirectoryName(executable)!, "Branding", "logo.svg");
            Assert.Equal(File.Exists(sourceLogo), File.Exists(installedLogo));
            if (File.Exists(sourceLogo))
            {
                Assert.Equal(Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(sourceLogo))), Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(installedLogo))));
                var logo = Find("BrandLogo");
                Assert.Equal(distribution + " logo", logo.Name);
                using var logoDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(20));
                while (logo.Properties.HelpText.ValueOrDefault != "Brand logo loaded")
                {
                    if (logoDeadline.IsCancellationRequested) throw new InvalidOperationException($"Brand logo did not load: {logo.Properties.HelpText.ValueOrDefault}");
                    await Task.Delay(100);
                }
                Assert.True(logo.BoundingRectangle.Height > 0);
                Assert.Null(window.FindFirstDescendant(cf => cf.ByAutomationId("BrandEmoji")));
            }
            else
            {
                Assert.Null(window.FindFirstDescendant(cf => cf.ByAutomationId("BrandLogo")));
                string emoji = root.TryGetProperty("logoEmoji", out var mark) ? mark.GetString() ?? "" : "";
                if (emoji.Length != 0) Assert.Equal(emoji, Find("BrandEmoji").Name);
            }
            // The startup read and the read of the list of systems start by
            // themselves when the window shows.
            await DetailsArea.OpenAsync(window);
            async Task Expect(string id, string expected)
            {
                using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(45));
                while (Find(id).Name != expected)
                {
                    if (deadline.IsCancellationRequested) throw new InvalidOperationException($"Expected installed {id}={expected}; observed {Find(id).Name}; {Find("ConnectionStatus").Name}; {Find("ConnectionStatus").Properties.HelpText.Value}; disconnectEnabled={Find("DisconnectEngine").IsEnabled}; disconnectOffscreen={Find("DisconnectEngine").IsOffscreen}");
                    await Task.Delay(100);
                }
            }
            await Expect("ConnectionStatus", "Ready");
            await Expect("StartupRoute", "Review your computer before installation");
            await Expect("StartupObservations", "Running: False; Existing: False; Lifecycle: ; Recovery: ; Install: none");
            Assert.Null(window.FindFirstDescendant(cf => cf.ByAutomationId("StartInstall")));
            using (var configurationDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(60)))
            {
                AutomationElement? configurationObservation=null;
                while (true)
                {
                    configurationObservation=window.FindFirstDescendant(cf=>cf.ByAutomationId("ConfigurationObservation"));
                    if (configurationObservation?.Name.Contains("installation authorization: unavailable") == true) break;
                    if (configurationDeadline.IsCancellationRequested) throw new InvalidOperationException($"Actual configuration RPC/view unavailable; {Find("StartupObservations").Name}; {Find("ConnectionStatus").Properties.HelpText.Value}; disconnectEnabled={Find("DisconnectEngine").IsEnabled}; disconnectOffscreen={Find("DisconnectEngine").IsOffscreen}");
                    await Task.Delay(100);
                }
                Assert.NotNull(configurationObservation);
            }
            using (var firstCompletion = new CancellationTokenSource(TimeSpan.FromSeconds(5)))
            {
                while(!Find("ReadConfiguration").Properties.HelpText.Value.EndsWith("; State:completed",StringComparison.Ordinal))
                {if(firstCompletion.IsCancellationRequested)throw new InvalidOperationException("First configuration view appeared without completed consumer");await Task.Delay(50);}
            }
            string initialGeneration=Find("ReadConfiguration").Properties.HelpText.Value;
            async Task TypePublicPassword(string id)
            {
                const string publicPassword="public component fixture password";
                var field=Find(id);field.Focus();
                Assert.True(field.Properties.HasKeyboardFocus.Value,$"Public {id} typing refused: keyboard focus not observed");
                string previous=field.Properties.HelpText.Value;
                int prior=string.IsNullOrEmpty(previous)?0:int.Parse(previous["InputChangeSequence:".Length..],System.Globalization.CultureInfo.InvariantCulture);
                FlaUI.Core.Input.Keyboard.Type(publicPassword);
                using var inputDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(5));
                while(field.Properties.HelpText.Value!=$"InputChangeSequence:{prior+publicPassword.Length}")
                {if(inputDeadline.IsCancellationRequested)throw new InvalidOperationException($"Public {id} input consumption not observed; {field.Properties.HelpText.Value}; focus={field.Properties.HasKeyboardFocus.Value}; read={Find("ReadConfiguration").Properties.HelpText.Value}");await Task.Delay(50);}
                Assert.True(field.Properties.HasKeyboardFocus.Value,$"Public {id} input receipt arrived without retained keyboard focus");
                Assert.Equal(initialGeneration,Find("ReadConfiguration").Properties.HelpText.Value);
            }
            // A TextBlock's text; "" for an empty one, which has no Name in WinUI.
            string Text(string id)=>DetailsArea.Text(window,id);
            // A page appears after the click that opens it is handled.
            async Task<AutomationElement> Shown(string id)
            {
                using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(10));
                while(true)
                {
                    var element=window.FindFirstDescendant(cf=>cf.ByAutomationId(id));
                    if(element is not null)return element;
                    if(deadline.IsCancellationRequested)throw new InvalidOperationException($"Installed preview element {id} did not appear");
                    await Task.Delay(100);
                }
            }
            // Selects one system and waits for the page's answer: Next, or the engine's reason.
            async Task<bool> Offered(int index)
            {
                (await Shown("ImageChoice")).AsListBox().Select(index);
                using var deadline=new CancellationTokenSource(TimeSpan.FromSeconds(5));
                while(!deadline.IsCancellationRequested)
                {
                    if(Find("SystemNext").IsEnabled)return true;
                    string problem=Text("SystemProblem");
                    if(problem.Length!=0&&problem!="Choose a system.")return false;
                    await Task.Delay(100);
                }
                return Find("SystemNext").IsEnabled;
            }
            // Step 1: no system is chosen at start.
            Assert.False(Find("SystemNext").IsEnabled);
            Assert.Equal("Choose a system.",Text("SystemProblem"));
            int imageCount=Find("ImageChoice").AsListBox().Items.Length;
            Assert.True(imageCount>0,"The list of systems is empty");
            // An image the engine does not admit keeps Next disabled; try the next one.
            int image=0;
            bool offeredImage=await Offered(image);
            Assert.Contains("content verified: False",Text("ImageFacts"));
            while(!offeredImage&&++image<imageCount)offeredImage=await Offered(image);
            if(!offeredImage)throw new InvalidOperationException($"No observed image is offered: {Text("SystemProblem")}");
            Find("SystemNext").AsButton().Invoke();
            // Step 2: the account and the disk.
            (await Shown("LinuxUsername")).AsTextBox().Text="fixture_user";
            await TypePublicPassword("LinuxPassword");
            await TypePublicPassword("LinuxPasswordConfirmation");
            var selectedEncryption=Find("LinuxEncryption").AsComboBox().SelectedItem;
            Assert.NotNull(selectedEncryption);
            Assert.Equal("No encryption",selectedEncryption.Text);
            // A separate install-purpose engine checks this plan (a second
            // elevation, original-user capture, the plan over the pipe) when
            // Next is chosen. The test never confirms an accepted intent, so it cannot install.
            Assert.False(Find("PrepareInstall").IsEnabled);
            // The engine's default size can exceed what a hosted volume holds.
            // Every observed volume holds at least 20 GB, the form's minimum.
            var diskSize=Find("LinuxDiskSize");
            if(diskSize.Patterns.RangeValue.IsSupported)diskSize.Patterns.RangeValue.Pattern.SetValue(20);
            else
            {
                var sizeText=diskSize.FindFirstDescendant(cf=>cf.ByControlType(FlaUI.Core.Definitions.ControlType.Edit))?.AsTextBox()??throw new InvalidOperationException("Disk size input is absent");
                sizeText.Text="20";sizeText.Focus();FlaUI.Core.Input.Keyboard.Type(FlaUI.Core.WindowsAPI.VirtualKeyShort.TAB);
            }
            var storageChoice=Find("StorageChoice").AsComboBox();
            storageChoice.Expand();int volumes=storageChoice.Items.Length;
            // The engine's eligible volumes (GPT basic data, NTFS, fixed, unencrypted),
            // with each drive's real free space, for the log of this run.
            string observedVolumes=string.Join(", ",storageChoice.Items.Select(item=>{string letter=item.Text.TrimEnd(':');try{return $"{letter}: {new DriveInfo(letter).AvailableFreeSpace>>30} GB free";}catch(ArgumentException){return letter;}}));
            storageChoice.Collapse();
            Console.WriteLine($"Observed storage volumes: {observedVolumes}");
            Assert.True(volumes>0,"No observed storage volume");
            // Try each offered image on each volume until the form makes a plan.
            // A new image means Back to step 1, then Next again.
            int lastOffered=image;
            while(true)
            {
                storageChoice=Find("StorageChoice").AsComboBox();
                for(int volume=0;volume<volumes&&!Find("PrepareInstall").IsEnabled;volume++)
                {
                    storageChoice.Expand();storageChoice.Select(volume);storageChoice.Collapse();
                    // The engine may read the image's size from its registry
                    // (GetNativeInstallSpace, up to 30 s) before the form can judge the plan.
                    using(var answered=new CancellationTokenSource(TimeSpan.FromSeconds(35)))
                        while(Text("InstallBlockedReason").StartsWith("Checking how much working space",StringComparison.Ordinal)&&!answered.IsCancellationRequested)await Task.Delay(100);
                    using var offered=new CancellationTokenSource(TimeSpan.FromSeconds(2));
                    while(!Find("PrepareInstall").IsEnabled&&!offered.IsCancellationRequested)await Task.Delay(50);
                }
                if(Find("PrepareInstall").IsEnabled||image+1>=imageCount)break;
                Find("AccountBack").AsButton().Invoke();
                bool next=false;
                while(!next&&++image<imageCount)next=await Offered(image);
                // No other offered image: step 2 again with the last one, for its refusal below.
                if(!next)await Offered(lastOffered);
                else lastOffered=image;
                Find("SystemNext").AsButton().Invoke();
                await Shown("StorageChoice");
                if(!next)break;
            }
            var prepareInstall=Find("PrepareInstall").AsButton();
            // The form keeps the image's working space (GetNativeInstallSpace)
            // free beside the Linux disk, as the Wails launchpad does. A runner
            // whose drives cannot hold the smallest disk beside it gets no plan
            // from any image (C: had 28 GB free in run 38908347372). Then the
            // refusal must be the form's space refusal, stated against the
            // drive's actual free space; there is no honest plan to check.
            bool planReachable=prepareInstall.IsEnabled;
            if(!planReachable)
            {
                string blocked=Text("InstallBlockedReason");
                var space=System.Text.RegularExpressions.Regex.Match(blocked,
                    "^([A-Z]): has (\\d+) GB free, and (?:about (\\d+) GB of working space to unpack .+ during the install \\(given back when it finishes\\)|the 15 GB Windows needs to keep working) has to stay free beside the Linux disk\\. Free up space first\\.$");
                if(!space.Success)throw new InvalidOperationException($"No observed image and volume made a complete plan; {blocked}; size={(diskSize.Patterns.RangeValue.IsSupported?diskSize.Patterns.RangeValue.Pattern.Value.Value:double.NaN)}");
                long statedFree=long.Parse(space.Groups[2].Value,System.Globalization.CultureInfo.InvariantCulture);
                long kept=space.Groups[3].Success?Math.Max(15,long.Parse(space.Groups[3].Value,System.Globalization.CultureInfo.InvariantCulture)):15;
                long actualFree=new DriveInfo(space.Groups[1].Value).AvailableFreeSpace>>30;
                Assert.True(Math.Abs(actualFree-statedFree)<=2,$"The form's free space ({statedFree} GB) is not the drive's ({actualFree} GB)");
                Assert.True(statedFree-kept<20,$"The form refused a drive that holds a 20 GB disk beside {kept} GB: {blocked}");
                Console.WriteLine($"Install plan check unreachable on this runner: {blocked} (observed volumes: {observedVolumes})");
            }
            if(planReachable)
            {
            Assert.Null(window.FindFirstDescendant(cf=>cf.ByAutomationId("InstallLinux")));
            string stateRoot=Path.Combine(Path.GetPathRoot(Environment.SystemDirectory)!,"wootc");
            bool stateRootBefore=Directory.Exists(stateRoot);
            prepareInstall.Invoke();
            string gateStatus="";
            using(var refusalDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(150)))
            {
                while((gateStatus=Text("InstallGateStatus")).Length==0||gateStatus.StartsWith("Checking this plan with the engine",StringComparison.Ordinal))
                {
                    if(refusalDeadline.IsCancellationRequested)throw new InvalidOperationException($"Install plan check did not finish; {Find("ConnectionStatus").Properties.HelpText.Value}");
                    await Task.Delay(100);
                }
            }
            bool accepted=gateStatus.Contains("accepted this plan",StringComparison.Ordinal);
            Assert.True(accepted||new[]{"Secure Boot","BitLocker","tested set"}.Any(text=>gateStatus.Contains(text,StringComparison.Ordinal)),
                $"The plan did not reach the engine's own validation: {gateStatus}");
            Assert.Equal(accepted,Find("InstallLinux").IsEnabled);
            // Back to step 2: the plan can be checked again.
            Find("ReviewBack").AsButton().Invoke();
            Assert.True((await Shown("PrepareInstall")).IsEnabled);
            Assert.Null(window.FindFirstDescendant(cf=>cf.ByAutomationId("InstallConfirmation")));
            Assert.Equal(stateRootBefore,Directory.Exists(stateRoot));
            Console.WriteLine($"Install plan check outcome: {gateStatus}");
            }
            // Drive a real second configuration RPC, then disconnect while its
            // consumer is pending. A late response must not restore the form.
            var secondRead=Find("ReadConfiguration").AsButton();
            string beforeFocus=secondRead.Properties.HelpText.Value;
            secondRead.Focus();
            Assert.Equal(beforeFocus,secondRead.Properties.HelpText.Value);
            using(var visibleDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(5)))
            {
                while(secondRead.IsOffscreen)
                {
                    if(visibleDeadline.IsCancellationRequested)throw new InvalidOperationException($"Focused configuration action remained offscreen; bounds={secondRead.BoundingRectangle}; focus={secondRead.Properties.HasKeyboardFocus.Value}");
                    await Task.Delay(50);
                }
            }
            Assert.True(secondRead.Properties.HasKeyboardFocus.Value);
            Assert.False(secondRead.IsOffscreen);
            using (var completionDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(5)))
            {
                while (!secondRead.IsEnabled || !secondRead.Properties.HelpText.Value.EndsWith("; State:completed", StringComparison.Ordinal))
                {
                    if (completionDeadline.IsCancellationRequested) throw new InvalidOperationException($"First configuration consumer did not complete; {secondRead.Properties.HelpText.Value}; enabled={secondRead.IsEnabled}");
                    await Task.Delay(50);
                }
            }
            string completedRead = secondRead.Properties.HelpText.Value;
            string generationPrefix = "ConfigurationGeneration:";
            Assert.StartsWith(generationPrefix, completedRead);
            long completedGeneration = long.Parse(completedRead[generationPrefix.Length..].Split(';')[0], System.Globalization.CultureInfo.InvariantCulture);
            long completedRequest = long.Parse(completedRead.Split(';')[1].Trim()["Request:".Length..], System.Globalization.CultureInfo.InvariantCulture);
            Assert.True(completedRequest > 0);
            bool CurrentRequestPending()
            {
                string observed = secondRead.Properties.HelpText.Value;
                string prefix=$"ConfigurationGeneration:{completedGeneration + 1}; Request:";
                return observed.StartsWith(prefix, StringComparison.Ordinal) && observed.EndsWith("; State:pending", StringComparison.Ordinal) && long.TryParse(observed[prefix.Length..].Split(';')[0], out long request) && request > completedRequest;
            }
            Assert.True(secondRead.IsEnabled);
            try { secondRead.Invoke(); }
            catch (Exception) { throw new InvalidOperationException($"Second read UI dispatch refused; before={completedRead}; after={secondRead.Properties.HelpText.Value}; enabled={secondRead.IsEnabled}"); }
            using (var pendingDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(5)))
            {
                while (secondRead.IsEnabled || !CurrentRequestPending())
                {
                    if (pendingDeadline.IsCancellationRequested) throw new InvalidOperationException("Actual second configuration read did not start");
                    await Task.Delay(50);
                }
            }
            // The disconnect action lives in the Details area: it must still be open.
            var detailsState=DetailsArea.State(window);
            Assert.True(detailsState==FlaUI.Core.Definitions.ExpandCollapseState.Expanded,$"The Details area is {detailsState}, not Expanded, before the disconnect action is checked");
            var disconnect=Find("DisconnectEngine").AsButton();
            disconnect.Focus();
            disconnect.Patterns.ScrollItem.PatternOrDefault?.ScrollIntoView();
            using(var disconnectDeadline=new CancellationTokenSource(TimeSpan.FromSeconds(5)))
            {
                while(disconnect.IsOffscreen)
                {
                    if(disconnectDeadline.IsCancellationRequested)throw new InvalidOperationException($"Focused disconnect action remained offscreen; bounds={disconnect.BoundingRectangle}; focus={disconnect.Properties.HasKeyboardFocus.Value}; details={DetailsArea.State(window)}; read={Find("ReadConfiguration").Properties.HelpText.Value}");
                    await Task.Delay(50);
                }
            }
            Assert.True(disconnect.IsEnabled);
            Assert.False(disconnect.IsOffscreen);
            disconnect.Invoke();
            await Expect("ConnectionStatus", "Offline");
            Assert.True(Find("DisconnectEngine").Properties.HelpText.Value == "ConfigurationReadPending:True", "Second configuration read completed before disconnect; overlap was not observed");
            Assert.False(Find("ReadConfiguration").IsEnabled);
            Assert.Null(window.FindFirstDescendant(cf=>cf.ByAutomationId("ConfigurationObservation")));
            window.Close();
            using var closeDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            await process.WaitForExitAsync(closeDeadline.Token);
            Assert.Equal(0, process.ExitCode);
        }
        finally
        {
            if (!process.HasExited) { process.CloseMainWindow(); if (!process.WaitForExit(5000)) { process.Kill(); process.WaitForExit(5000); } }
        }
    }
}
