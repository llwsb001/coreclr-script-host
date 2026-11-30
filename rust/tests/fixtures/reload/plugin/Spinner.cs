using ReloadFixtureSupport;

namespace ScriptCore;

public sealed class Spinner
{
    public float Position { get; private set; }

    public void Tick(float delta) => Position = Step.Advance(Position, delta);
}
