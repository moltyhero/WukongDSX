using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

internal static class Program
{
    private const uint GameAppId = 2358720;
    private const string ModId = "wukong.dsx.haptics";
    private const string GameProcessName = "b1-Win64-Shipping";
    private static DateTime LastHapticsSentAt = DateTime.MinValue;
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = null
    };

    private static readonly IReadOnlyDictionary<string, HapticPreset> Presets =
        new Dictionary<string, HapticPreset>(StringComparer.Ordinal)
        {
            ["light_attack"] = new(0, 100, 58, 55),
            ["light_attack_1"] = new(0, 90, 38, 45),
            ["light_attack_2"] = new(0, 105, 48, 48),
            ["light_attack_3"] = new(2, 115, 56, 50),
            ["light_attack_4"] = new(0, 125, 64, 55),
            ["light_attack_5"] = new(2, 140, 74, 60),
            ["heavy_attack"] = new(4, 65, 128, 115),
            ["heavy_charge_0"] = new(0, 40, 20, 50),
            ["heavy_charge_1"] = new(0, 45, 28, 70),
            ["heavy_charge_2"] = new(2, 58, 52, 85),
            ["heavy_charge_3"] = new(2, 72, 82, 100),
            ["staff_spin"] = new(2, 130, 60, 75),
            ["cloudstep_strike"] = new(4, 78, 148, 135),
            ["immobilize_break"] = new(4, 58, 170, 175),
            ["dodge"] = new(2, 95, 55, 75),
            ["jump"] = new(0, 45, 38, 60),
            ["spell"] = new(2, 72, 96, 145),
            ["healing"] = new(2, 58, 72, 120),
            ["item_pickup"] = new(0, 170, 52, 70),
            ["gourd_pickup"] = new(2, 72, 64, 90),
            ["soul_pickup"] = new(2, 105, 88, 125),
            ["chest_pickup"] = new(4, 48, 132, 180),
            ["herb_pickup"] = new(0, 195, 38, 55),
            ["impact"] = new(4, 42, 138, 170),
            ["damage"] = new(4, 38, 175, 190)
        };

    private static async Task<int> Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--self-test")
        {
            return RunSelfTest();
        }

        if (args.Length == 0 || !Directory.Exists(args[0]))
        {
            Console.Error.WriteLine(
                "Usage: WukongDSX.Bridge <path-to-ue4ss\\Mods\\WukongDSX\\queue> "
                + "[--game-child] [--log-file <path>]");
            return 2;
        }
        string queueDirectory = args[0];
        bool stopWithGame = false;
        string? logFilePath = null;
        for (int index = 1; index < args.Length; index++)
        {
            if (args[index] == "--game-child" && !stopWithGame)
            {
                stopWithGame = true;
            }
            else if (args[index] == "--log-file"
                && logFilePath is null
                && index + 1 < args.Length
                && !string.IsNullOrWhiteSpace(args[index + 1]))
            {
                logFilePath = args[++index];
            }
            else
            {
                Console.Error.WriteLine($"Unknown or invalid bridge argument '{args[index]}'.");
                return 2;
            }
        }

        FileStream bridgeLock;
        try
        {
            bridgeLock = new FileStream(
                Path.Combine(queueDirectory, ".bridge.lock"),
                FileMode.OpenOrCreate,
                FileAccess.ReadWrite,
                FileShare.None);
        }
        catch (IOException exception)
        {
            Console.Error.WriteLine($"Could not acquire the bridge lock: {exception.Message}");
            return 1;
        }
        catch (UnauthorizedAccessException exception)
        {
            Console.Error.WriteLine($"Could not acquire the bridge lock: {exception.Message}");
            return 1;
        }
        using var bridgeLockHandle = bridgeLock;

        StreamWriter? logWriter;
        try
        {
            logWriter = logFilePath is null
                ? null
                : new StreamWriter(new FileStream(
                    Path.GetFullPath(logFilePath),
                    FileMode.Append,
                    FileAccess.Write,
                    FileShare.Read))
                {
                    AutoFlush = true
                };
        }
        catch (IOException exception)
        {
            Console.Error.WriteLine($"Could not open bridge log: {exception.Message}");
            return 1;
        }
        catch (UnauthorizedAccessException exception)
        {
            Console.Error.WriteLine($"Could not open bridge log: {exception.Message}");
            return 1;
        }
        using var bridgeLogWriter = logWriter;
        if (bridgeLogWriter is not null)
        {
            TextWriter synchronizedLog = TextWriter.Synchronized(bridgeLogWriter);
            Console.SetOut(synchronizedLog);
            Console.SetError(synchronizedLog);
        }

        int port;
        try
        {
            port = ReadDsxPort();
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
        {
            Console.Error.WriteLine($"Could not read the DSX UDP port: {exception.Message}");
            return 1;
        }

        using var udp = new UdpClient(AddressFamily.InterNetwork);
        udp.Connect(IPAddress.Loopback, port);
        using var cancellation = new CancellationTokenSource();

        Console.CancelKeyPress += (_, eventArgs) =>
        {
            eventArgs.Cancel = true;
            cancellation.Cancel();
        };

        DiscardPendingEvents(queueDirectory);
        var firstReply = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        Task receiver = ReceiveRepliesAsync(udp, firstReply, cancellation.Token);
        await SendStatusAsync(udp);
        await SendStopHapticsAsync(udp);
        Task replyWait = await Task.WhenAny(firstReply.Task, Task.Delay(TimeSpan.FromSeconds(2), cancellation.Token));
        if (replyWait == firstReply.Task)
        {
            Console.WriteLine("DSX responded to the status query.");
        }
        else
        {
            Console.Error.WriteLine(
                "No DSX UDP response. Check that DSX is running and Legacy Incoming UDP is enabled.");
        }

        Console.WriteLine($"WukongDSX bridge active; DSX loopback UDP port {port}.");
        if (stopWithGame)
        {
            Console.WriteLine("Auto-started bridge will stop when the game closes.");
        }
        else
        {
            Console.WriteLine("Press Ctrl+C to stop.");
        }
        Task? gameMonitor = stopWithGame ? MonitorGameLifetimeAsync(cancellation) : null;

        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                foreach (string eventFile in Directory.EnumerateFiles(queueDirectory, "*.evt")
                             .OrderBy(path => path, StringComparer.Ordinal))
                {
                    await ProcessEventFileAsync(eventFile, udp);
                }

                await Task.Delay(TimeSpan.FromMilliseconds(20), cancellation.Token);
            }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
        }
        finally
        {
            cancellation.Cancel();
            await receiver;
            if (gameMonitor is not null)
            {
                await gameMonitor;
            }
        }

        return 0;
    }

    private static async Task MonitorGameLifetimeAsync(CancellationTokenSource cancellation)
    {
        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                Process[] gameProcesses = Process.GetProcessesByName(GameProcessName);
                bool gameRunning = gameProcesses.Length > 0;
                foreach (Process gameProcess in gameProcesses)
                {
                    gameProcess.Dispose();
                }

                if (!gameRunning)
                {
                    Console.WriteLine("Game process ended; stopping the bridge.");
                    cancellation.Cancel();
                    return;
                }

                await Task.Delay(TimeSpan.FromSeconds(1), cancellation.Token);
            }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
        }
    }

    private static void DiscardPendingEvents(string queueDirectory)
    {
        int discarded = 0;
        foreach (string eventFile in Directory.EnumerateFiles(queueDirectory, "*.evt"))
        {
            try
            {
                File.Delete(eventFile);
                discarded++;
            }
            catch (IOException exception)
            {
                Console.Error.WriteLine($"Could not discard old event '{eventFile}': {exception.Message}");
            }
            catch (UnauthorizedAccessException exception)
            {
                Console.Error.WriteLine($"Could not discard old event '{eventFile}': {exception.Message}");
            }
        }

        if (discarded > 0)
        {
            Console.WriteLine($"Discarded {discarded} queued event(s) from before bridge startup.");
        }
    }

    private static int ReadDsxPort()
    {
        string portFile = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "DSX",
            "DSX_UDP_PortNumber.txt");

        if (!File.Exists(portFile))
        {
            Console.WriteLine("DSX port file not found; using the documented default port 6969.");
            return 6969;
        }

        string value = File.ReadAllText(portFile).Trim();
        if (!int.TryParse(value, out int port) || port is < 1 or > 65535)
        {
            throw new InvalidDataException($"Invalid port value in {portFile}.");
        }
        return port;
    }

    private static async Task ProcessEventFileAsync(string eventFile, UdpClient udp)
    {
        string action;
        try
        {
            action = (await File.ReadAllTextAsync(eventFile)).Trim();
            File.Delete(eventFile);
        }
        catch (IOException exception)
        {
            Console.Error.WriteLine($"Could not consume event file '{eventFile}': {exception.Message}");
            return;
        }
        catch (UnauthorizedAccessException exception)
        {
            Console.Error.WriteLine($"Could not consume event file '{eventFile}': {exception.Message}");
            return;
        }

        if (!Presets.TryGetValue(action, out HapticPreset? preset) || preset is null)
        {
            Console.Error.WriteLine($"Ignoring unknown gameplay event '{action}'.");
            return;
        }

        TimeSpan remainingDelay = TimeSpan.FromMilliseconds(25) - (DateTime.UtcNow - LastHapticsSentAt);
        if (remainingDelay > TimeSpan.Zero)
        {
            await Task.Delay(remainingDelay);
        }

        byte[] payload = CreateHapticsPayload(preset);
        if (payload.Length > 65507)
        {
            throw new InvalidOperationException("The generated DSX packet exceeds the UDP payload limit.");
        }

        try
        {
            await udp.SendAsync(payload, payload.Length);
            LastHapticsSentAt = DateTime.UtcNow;
            Console.WriteLine($"Sent haptics preset: {action}");
        }
        catch (SocketException exception)
        {
            Console.Error.WriteLine($"Could not send haptics to DSX: {exception.Message}");
        }
    }

    private static byte[] CreateHapticsPayload(HapticPreset preset)
    {
        var packet = new
        {
            ModId,
            AppId = GameAppId,
            Instructions = new[]
            {
                new
                {
                    Type = 10,
                    Parameters = new[] { -1, 1, preset.Waveform, preset.FrequencyHz, preset.Intensity, preset.DurationMs }
                }
            }
        };
        return Encoding.ASCII.GetBytes(JsonSerializer.Serialize(packet, JsonOptions));
    }

    private static async Task SendStopHapticsAsync(UdpClient udp)
    {
        byte[] payload = CreateStopHapticsPayload();
        await udp.SendAsync(payload, payload.Length);
    }

    private static int RunSelfTest()
    {
        foreach ((string action, HapticPreset preset) in Presets)
        {
            using JsonDocument packet = JsonDocument.Parse(CreateHapticsPayload(preset));
            JsonElement instruction = packet.RootElement.GetProperty("Instructions")[0];
            JsonElement parameters = instruction.GetProperty("Parameters");

            if (instruction.GetProperty("Type").GetInt32() != 10
                || parameters.GetArrayLength() != 6
                || parameters[0].GetInt32() != -1
                || parameters[1].GetInt32() != 1
                || parameters[2].GetInt32() != preset.Waveform
                || parameters[3].GetInt32() != preset.FrequencyHz
                || parameters[4].GetInt32() != preset.Intensity
                || parameters[5].GetInt32() != preset.DurationMs
                || preset.FrequencyHz is < 20 or > 500
                || preset.Intensity is < 0 or > 255
                || preset.DurationMs is < 1 or > 5000)
            {
                Console.Error.WriteLine($"Invalid DSX haptics packet for '{action}'.");
                return 1;
            }
        }

        using JsonDocument stopPacket = JsonDocument.Parse(CreateStopHapticsPayload());
        JsonElement stopInstruction = stopPacket.RootElement.GetProperty("Instructions")[0];
        JsonElement stopParameters = stopInstruction.GetProperty("Parameters");
        if (stopInstruction.GetProperty("Type").GetInt32() != 10
            || stopParameters.GetArrayLength() != 2
            || stopParameters[0].GetInt32() != -1
            || stopParameters[1].GetInt32() != 0)
        {
            Console.Error.WriteLine("Invalid DSX stop-haptics packet.");
            return 1;
        }

        Console.WriteLine($"Validated DSX haptics packets for {Presets.Count} gameplay events.");
        return 0;
    }

    private static byte[] CreateStopHapticsPayload()
    {
        var packet = new
        {
            ModId,
            AppId = GameAppId,
            Instructions = new[]
            {
                new
                {
                    Type = 10,
                    Parameters = new[] { -1, 0 }
                }
            }
        };
        return Encoding.ASCII.GetBytes(JsonSerializer.Serialize(packet, JsonOptions));
    }

    private static async Task SendStatusAsync(UdpClient udp)
    {
        var packet = new
        {
            ModId,
            AppId = GameAppId,
            Instructions = new[] { new { Type = 0, Parameters = Array.Empty<int>() } }
        };
        byte[] payload = Encoding.ASCII.GetBytes(JsonSerializer.Serialize(packet, JsonOptions));
        await udp.SendAsync(payload, payload.Length);
    }

    private static async Task ReceiveRepliesAsync(
        UdpClient udp,
        TaskCompletionSource<bool> firstReply,
        CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            try
            {
                UdpReceiveResult result = await udp.ReceiveAsync(cancellationToken);
                using JsonDocument response = JsonDocument.Parse(result.Buffer);
                firstReply.TrySetResult(true);
                if (!response.RootElement.TryGetProperty("Diagnostics", out JsonElement diagnostics)
                    || diagnostics.ValueKind != JsonValueKind.Array)
                {
                    continue;
                }

                foreach (JsonElement diagnostic in diagnostics.EnumerateArray())
                {
                    string? code = diagnostic.TryGetProperty("Code", out JsonElement codeElement)
                        ? codeElement.GetString()
                        : null;
                    string? message = diagnostic.TryGetProperty("Message", out JsonElement messageElement)
                        ? messageElement.GetString()
                        : null;
                    Console.Error.WriteLine($"DSX [{code ?? "diagnostic"}]: {message ?? "No details returned."}");
                }
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                return;
            }
            catch (JsonException exception)
            {
                Console.Error.WriteLine($"Ignored malformed DSX response: {exception.Message}");
            }
            catch (SocketException exception) when (!cancellationToken.IsCancellationRequested)
            {
                Console.Error.WriteLine($"DSX UDP receive failed: {exception.Message}");
                try
                {
                    await Task.Delay(TimeSpan.FromMilliseconds(250), cancellationToken);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    return;
                }
            }
        }
    }

    private sealed record HapticPreset(int Waveform, int FrequencyHz, int Intensity, int DurationMs);
}
