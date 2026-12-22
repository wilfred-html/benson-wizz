using Benson.Core.Models;
using Benson.Core.Security;
using NUnit.Framework;

namespace Benson.Tests;

/// <summary>Benson asks before it presses the button that sends a form on a website, unless the user just said to. The Mac has the same tests.</summary>
[TestFixture]
public sealed class SubmitCardTests
{
    private static SafetyRisk? Risk(string label, string command = "", string title = "Contact us", string app = "Google Chrome",
        string url = "", bool tainted = true, string op = "press") =>
        SafetyGate.EvaluateRisk(
            new ActionStep { Op = op, Label = label },
            frontmostApp: app,
            targetElementTitle: label,
            webTainted: tainted,
            outbound: new SafetyOutboundContext(WindowTitle: title, BrowserUrl: url, UserAskedToSubmit: SubmitPolicy.CommandAsksToSubmit(command)));

    [Test]
    public void TheButtonThatSendsAFormAsksFirst()
    {
        foreach (var label in new[] { "Submit", "SUBMIT", "Submit application", "Submit my order", "Review and submit", "Submit button", "Save & submit" })
            foreach (var op in new[] { "press", "click", "ax_press", "ocr_click" })
                Assert.That(Risk(label, "apply for this job for me", op: op), Is.Not.Null, $"{label} {op}");
        Assert.That(Risk("Submit", tainted: false), Is.Not.Null);
        Assert.That(Risk("Submit")!.HardBlocked, Is.False);
    }

    [TestCase("fill this in and submit it")]
    [TestCase("click submit")]
    [TestCase("Press the submit button, please.")]
    [TestCase("submit")]
    [TestCase("put my details in and send it off")]
    [TestCase("send the form")]
    [TestCase("send my application")]
    [TestCase("I want you to submit this")]
    [TestCase("fill in the form for me and submit it")]
    public void NoCardWhenTheUserJustSaidToSubmit(string command) => Assert.That(Risk("Submit", command), Is.Null);

    [TestCase("fill it in but don't submit it")]
    [TestCase("fill it in but don\u2019t submit it")]
    [TestCase("don't press the submit button")]
    [TestCase("stop before you submit it")]
    [TestCase("fill in the form so I can submit it")]
    [TestCase("get it ready to submit")]
    [TestCase("let me check it, then submit")]
    [TestCase("fill this in, I'll submit it myself")]
    [TestCase("do everything without actually submitting")]
    [TestCase("send Anna a message")]
    [TestCase("fill in the form")]
    [TestCase("how do I submit this")]
    [TestCase("")]
    public void StillAsksWhenTheUserHeldItBackOrMeantSomethingElse(string command) => Assert.That(Risk("Submit", command), Is.Not.Null);

    [Test]
    public void SearchingSigningInAndOtherButtonsStayQuick()
    {
        Assert.That(Risk("Submit search"), Is.Null);
        Assert.That(Risk("Submit query"), Is.Null);
        Assert.That(Risk("Submit", title: "Sign in - Example"), Is.Null);
        Assert.That(Risk("Submit", title: "Log in to your account"), Is.Null);
        Assert.That(Risk("Submit", title: "Search | City Library"), Is.Null);
        Assert.That(Risk("Submit", title: "Research grant application"), Is.Not.Null);
        foreach (var label in new[] { "Next", "How to submit a claim", "Submissions", "Submitted forms", "Continue", "Cancel" })
            Assert.That(Risk(label), Is.Null, label);
        Assert.That(Risk("Submit", app: "Visual Studio"), Is.Null, "only websites");
    }

    [Test]
    public void TheCardSaysWhatAndWhere()
    {
        var risk = Risk("Submit application", url: "https://jobs.example.com/apply/12");
        Assert.That(risk, Is.Not.Null);
        var copy = ConfirmCopy.For(new PendingConfirmation(risk!.Summary, risk.Reason, risk.Preview));
        Assert.That(copy.Title, Is.EqualTo("Click \u201CSubmit application\u201D on jobs.example.com?"));
        Assert.That(copy.Message, Is.EqualTo("This sends the form. You may not be able to take it back."));
        Assert.That(copy.Detail, Is.Empty);
    }
}
