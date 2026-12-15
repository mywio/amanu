using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Amanu.Core.Sessions;
using static Amanu.Core.Localization.Localized;

namespace Amanu.App;

internal sealed class MeetingParticipantsPane : DockPanel
{
    private readonly TextBox input;
    private readonly Button add;
    private readonly Button remove;
    private readonly ListBox list = new();
    private readonly TextBlock status = Ui.Status("", Ui.Caution);
    private string? directory;
    private string? lastDirectory;

    public MeetingParticipantsPane()
    {
        Margin = new Thickness(12);
        var (field, box) = Ui.Field(T("Participant name", "Имя участника"));
        input = box;
        input.KeyDown += (_, args) =>
        {
            if (args.Key != Key.Enter) return;
            args.Handled = true;
            AddName();
        };
        add = Ui.Button(T("Add", "Добавить"), AddName);
        remove = Ui.Button(T("Remove", "Удалить"), RemoveName);
        list.SelectionChanged += (_, _) => remove.IsEnabled = list.SelectedItem is string;
        System.Windows.Automation.AutomationProperties.SetName(list, T("Meeting participants", "Участники встречи"));

        var controls = new DockPanel();
        foreach (var button in new[] { remove, add })
        {
            button.Margin = new Thickness(6, 0, 0, 0);
            SetDock(button, Dock.Right);
            controls.Children.Add(button);
        }
        controls.Children.Add(field);
        SetDock(controls, Dock.Top);
        Children.Add(controls);
        SetDock(status, Dock.Top);
        Children.Add(status);
        list.Margin = new Thickness(0, 6, 0, 0);
        Children.Add(list);
    }

    public void ShowMeeting(string? path)
    {
        directory = path;
        if (path is not null && path != lastDirectory)
        {
            input.Clear();
            lastDirectory = path;
        }
        input.IsEnabled = add.IsEnabled = path is not null;
        if (!Display(() => path is null ? [] : MeetingParticipants.Read(path)))
        {
            list.ItemsSource = null;
            input.IsEnabled = add.IsEnabled = false;
        }
        remove.IsEnabled = list.SelectedItem is string;
    }

    private void AddName()
    {
        if (directory is not { } path) return;
        if (Display(() => MeetingParticipants.Add(path, input.Text)))
        {
            input.Clear();
            input.Focus();
        }
    }

    private void RemoveName()
    {
        if (directory is { } path && list.SelectedItem is string name)
            Display(() => MeetingParticipants.Remove(path, name));
    }

    private bool Display(Func<IReadOnlyList<string>> readOrEdit)
    {
        try
        {
            list.ItemsSource = readOrEdit();
            status.Visibility = Visibility.Collapsed;
            return true;
        }
        catch (Exception exception) when (exception is IOException or JsonException or InvalidOperationException or UnauthorizedAccessException)
        {
            status.Text = T("Couldn’t update participants", "Не удалось обновить список участников") + " — " + exception.Message;
            status.Visibility = Visibility.Visible;
            return false;
        }
    }
}
