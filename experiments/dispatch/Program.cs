using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;

static unsafe partial class DispatchBench
{
    const int CallsPerPass = 65_536;
    static Counter[] Instances = [];
    static Dictionary<int, Counter> ById = new();

    sealed class Counter
    {
        public int Value;
        public void Tick(int delta) => Value += delta;
    }

    readonly struct Entry(delegate*<int, int, void> tick, int id)
    {
        public readonly delegate*<int, int, void> Tick = tick;
        public readonly int Id = id;
    }

    readonly struct Routes(delegate*<int, int, void> switchTick, delegate*<int, int, void>[] stubs)
    {
        public readonly delegate*<int, int, void> SwitchTick = switchTick;
        public readonly delegate*<int, int, void>[] Stubs = stubs;
    }

    static void DictionaryTick(int id, int delta) => ById[id].Tick(delta);

    static void Run(Entry[] calls, int repeats)
    {
        for (int pass = 0; pass < repeats; pass++)
            foreach (Entry call in calls)
                call.Tick(call.Id, 1);
    }

    static void Measure(int count, int rounds, int repeats)
    {
        Instances = new Counter[count];
        ById = new Dictionary<int, Counter>(count);
        for (int id = 0; id < count; id++)
            ById.Add(id, Instances[id] = new Counter());

        Routes routes = CreateRoutes(count);
        var ids = new int[CallsPerPass];
        for (int i = 0; i < ids.Length; i++)
            ids[i] = i % count;
        new Random(2026).Shuffle(ids.AsSpan());

        Entry[][] schedules = [new Entry[ids.Length], new Entry[ids.Length], new Entry[ids.Length]];
        var visits = new int[count];
        for (int i = 0; i < ids.Length; i++)
        {
            int id = ids[i];
            visits[id]++;
            schedules[0][i] = new Entry(&DictionaryTick, id);
            schedules[1][i] = new Entry(routes.SwitchTick, id);
            schedules[2][i] = new Entry(routes.Stubs[id], id);
        }

        string[] strategies = ["dictionary", "switch", "stubs"];
        double[][] samples = [new double[rounds], new double[rounds], new double[rounds]];
        foreach (Entry[] schedule in schedules)
            Run(schedule, 1);
        for (int round = 0; round < rounds; round++)
        {
            for (int offset = 0; offset < schedules.Length; offset++)
            {
                int strategy = (round + offset) % schedules.Length;
                foreach (Counter instance in Instances)
                    instance.Value = 0;
                long start = Stopwatch.GetTimestamp();
                Run(schedules[strategy], repeats);
                double ns = Stopwatch.GetElapsedTime(start).TotalNanoseconds / ((long)CallsPerPass * repeats);
                samples[strategy][round] = ns;
                for (int id = 0; id < count; id++)
                    if (Instances[id].Value != visits[id] * repeats)
                        throw new InvalidOperationException($"{strategies[strategy]} 未更新预期的实例 {id}");
            }
        }

        for (int strategy = 0; strategy < schedules.Length && rounds > 0; strategy++)
        {
            Array.Sort(samples[strategy]);
            double[] values = samples[strategy];
            double median = (values[(rounds - 1) / 2] + values[rounds / 2]) / 2;
            Console.WriteLine(FormattableString.Invariant($"{count}\t{strategies[strategy]}\t{values[0]:F3}\t{median:F3}\t{values[^1]:F3}"));
        }
    }

    static void Main(string[] args)
    {
        int rounds = int.Parse(args[0], CultureInfo.InvariantCulture);
        int repeats = int.Parse(args[1], CultureInfo.InvariantCulture);
        foreach (int count in ScriptCounts)
            Measure(count, rounds, repeats);
    }
}
