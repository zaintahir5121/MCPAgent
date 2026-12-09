using System.Globalization;
using System.Text.RegularExpressions;
using Avantra.AIAdvisory.Application.Abstractions;
using Avantra.AIAdvisory.Domain.Advisory;
using Avantra.AIAdvisory.Domain.Catalogue;

namespace Avantra.AIAdvisory.Application.Requirements;

/// <summary>
/// Deterministic requirements extractor. Always available (no model needed), used as a fallback when the AI
/// provider is not configured or fails, and as a cross-check for numbers the LLM extracts.
/// </summary>
public sealed partial class HeuristicRequirementsExtractor : IRequirementsExtractor
{
    public string Name => "heuristic";

    [GeneratedRegex(@"(?<num>\d{1,3}(?:[,\s]\d{3})+|\d+(?:\.\d+)?)\s*(?<k>k\b)?\s*\+?\s*-?\s*(?<what>employees|employee|staff|people|person|personnel|workers|project\s+managers|pms|portfolio\s+managers|resource\s+managers|business\s+units|bus\b|divisions|executives|team\s+members|contributors|engineers|developers)", RegexOptions.IgnoreCase)]
    private static partial Regex CountPattern();

    // "portfolio, resource and financial management" -> "portfolio management, resource management and financial management"
    // Contact-centre roles, e.g. "450 contact centre agents", "40 supervisors". "AI agents" is deliberately not matched.
    [GeneratedRegex(@"(?<num>\d{1,3}(?:[,\s]\d{3})+|\d+(?:\.\d+)?)\s*(?<k>k\b)?\s*\+?\s*(?:(?:service|support|customer\s+service|customer\s+care|contact[\s-]cent(?:er|re)|call[\s-]cent(?:er|re)|live)\s+)?(?<what>agents|advisors|advisers|reps|representatives|supervisors|team\s+leads|team\s+leaders)\b", RegexOptions.IgnoreCase)]
    private static partial Regex ServiceRolePattern();

    // Interaction volumes, e.g. "5 million calls a year", "400k cases per month", "5 million volumes".
    [GeneratedRegex(@"(?<num>\d{1,3}(?:,\d{3})+|\d+(?:\.\d+)?)\s*(?<mult>million|mn|m|k|thousand)?\s*(?:customer\s+|inbound\s+|support\s+)?(?<what>calls|cases|interactions|contacts|tickets|conversations|chats|emails|volumes?)\b(?:[^.\n]{0,15}?\b(?:per|a|each|every)\s+(?<unit>year|month|day|week|annum)|\s*(?<unit2>annually|yearly|monthly|daily|weekly))?", RegexOptions.IgnoreCase)]
    private static partial Regex VolumePattern();

    [GeneratedRegex(@"\b(?!management\b|planning\b|governance\b)([a-z]+)(\s*(?:,|\band\b|&|/)\s*)(?!management\b|planning\b|governance\b)([a-z]+)\s+(management|planning|governance)\b")]
    private static partial Regex SharedHead();

    internal static string ExpandSharedHeads(string lower)
    {
        for (var i = 0; i < 6; i++)
        {
            var next = SharedHead().Replace(lower, "$1 $4$2$3 $4");
            if (next == lower) break;
            lower = next;
        }
        return lower;
    }

    [GeneratedRegex(@"(?<=[.!?;\n])\s+|\n")]
    private static partial Regex SentenceSplit();

    private static readonly string[] MustMarkers = ["must", "need", "needs", "require", "requires", "required", "critical", "mandatory", "essential", "have to"];
    private static readonly string[] CouldMarkers = ["nice to have", "would like", "optionally", "optional", "could", "maybe", "in the future", "eventually", "later"];

    private static readonly string[] KnownSystems =
        ["Jira", "Azure DevOps", "ServiceNow", "SAP", "Salesforce", "Workday", "Oracle", "Microsoft Project", "MS Project", "Microsoft Teams", "MS Teams", "Power BI", "Smartsheet", "Excel", "GitHub", "Tableau", "Dynamics 365",
         "Genesys", "Avaya", "Amazon Connect", "Five9", "NICE", "Cisco", "Zendesk", "Freshdesk", "Twilio", "Siebel", "Service Cloud"];

    private static readonly (string Channel, string[] Words)[] ChannelWords =
    [
        ("Phone", ["phone", "voice", "calls", "call centre", "call center", "ivr", "telephony"]),
        ("Email", ["email", "e-mail"]),
        ("Chat", ["chat", "live chat", "web chat"]),
        ("Messaging", ["whatsapp", "sms", "messaging", "messenger"]),
        ("Social", ["social media", "facebook", "instagram", "twitter"]),
        ("Self-service", ["self-service", "self service", "portal", "help centre", "help center", "faq"]),
    ];

    public Task<RequirementProfile?> ExtractAsync(string text, VendorPack pack, CancellationToken ct)
    {
        text ??= string.Empty;
        var org = ExtractOrganization(text);
        var requirements = new List<Requirement>();
        var unmapped = new List<string>();

        var sentences = SentenceSplit().Split(text).Select(s => s.Trim()).Where(s => s.Length > 0).ToList();
        foreach (var sentence in sentences)
        {
            var lower = ExpandSharedHeads(sentence.ToLowerInvariant());
            var priority = DetectPriority(lower);
            var matchedAny = false;
            foreach (var cap in pack.Capabilities)
            {
                var hit = Terms(cap).FirstOrDefault(t => ContainsTerm(lower, t));
                if (hit is null) continue;
                matchedAny = true;
                var existing = requirements.FindIndex(r => r.CapabilityCode == cap.Code);
                if (existing >= 0)
                {
                    // Keep the statement where the customer expressed the strongest need.
                    if (requirements[existing].Priority < priority)
                        requirements[existing] = requirements[existing] with { Priority = priority, Statement = $"{cap.Name} (from: \"{Trim(sentence)}\")" };
                    continue;
                }
                requirements.Add(new Requirement($"R{requirements.Count + 1}", $"{cap.Name} (from: \"{Trim(sentence)}\")", cap.Code, priority, RequirementOrigin.Stated));
            }

            if (!matchedAny && LooksLikeRequirement(lower))
                unmapped.Add(Trim(sentence));
        }

        // Inference: methodology mentions imply agile capabilities, but only as "Should" and flagged as inferred.
        if (org.Methodology is "agile" or "hybrid")
            AddInferred(requirements, pack, "agile-planning", "Agile delivery mentioned - agile planning capability inferred.");
        if (org.ExistingSystems.Any(s => s is "Jira" or "Azure DevOps" or "ServiceNow" or "GitHub"))
            AddInferred(requirements, pack, "toolchain-integration", $"Existing delivery tools ({string.Join(", ", org.ExistingSystems)}) must stay in sync with planning - integration inferred.");
        if ((org.ServiceAgents ?? 0) > 0 || (org.AnnualInteractions ?? 0) > 0)
            AddInferred(requirements, pack, "case-management", "A contact centre handling customer interactions needs case management.");
        if (org.Channels.Count > 1)
            AddInferred(requirements, pack, "omni-channel-routing", $"Several channels ({string.Join(", ", org.Channels)}) must be routed to the right agents.");
        if ((org.ProjectManagers ?? 0) > 0 && requirements.Exists(r => r.CapabilityCode == "resource-management"))
            AddInferred(requirements, pack, "time-tracking", "Resource management for many project managers usually requires time/actuals capture.");

        return Task.FromResult<RequirementProfile?>(new RequirementProfile(pack.Vendor.Code, org, requirements, unmapped, Name));
    }

    internal static OrganizationProfile ExtractOrganization(string text)
    {
        int? employees = null, pms = null, portfolio = null, rms = null, bus = null, execs = null, team = null;
        foreach (Match m in CountPattern().Matches(text))
        {
            var raw = m.Groups["num"].Value.Replace(",", "").Replace(" ", "");
            if (!double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var n)) continue;
            if (m.Groups["k"].Success) n *= 1000;
            var value = (int)Math.Round(n);
            var what = m.Groups["what"].Value.ToLowerInvariant();
            switch (what)
            {
                case var w when w.StartsWith("project"): pms ??= value; break;
                case "pms": pms ??= value; break;
                case var w when w.StartsWith("portfolio"): portfolio ??= value; break;
                case var w when w.StartsWith("resource"): rms ??= value; break;
                case var w when w.StartsWith("business") || w is "bus" or "divisions": bus ??= value; break;
                case "executives": execs ??= value; break;
                case var w when w.StartsWith("team") || w is "contributors" or "engineers" or "developers": team ??= value; break;
                default: employees ??= value; break;
            }
        }

        int? agents = null, supervisors = null;
        foreach (Match m in ServiceRolePattern().Matches(text))
        {
            if (!double.TryParse(m.Groups["num"].Value.Replace(",", "").Replace(" ", ""), NumberStyles.Float, CultureInfo.InvariantCulture, out var n)) continue;
            if (m.Groups["k"].Success) n *= 1000;
            var what = m.Groups["what"].Value.ToLowerInvariant();
            if (what.StartsWith("supervisor") || what.StartsWith("team")) supervisors ??= (int)Math.Round(n);
            else agents ??= (int)Math.Round(n);
        }

        long? interactions = null;
        foreach (Match m in VolumePattern().Matches(text))
        {
            if (!double.TryParse(m.Groups["num"].Value.Replace(",", ""), NumberStyles.Float, CultureInfo.InvariantCulture, out var n)) continue;
            n *= m.Groups["mult"].Value.ToLowerInvariant() switch { "million" or "mn" or "m" => 1_000_000, "k" or "thousand" => 1_000, _ => 1 };
            var unit = (m.Groups["unit"].Success ? m.Groups["unit"].Value : m.Groups["unit2"].Value).ToLowerInvariant();
            n *= unit switch { "month" or "monthly" => 12, "week" or "weekly" => 52, "day" or "daily" => 365, _ => 1 }; // no unit: taken as per year
            if (n >= 1000) { interactions ??= (long)Math.Round(n); }
        }

        var lower = text.ToLowerInvariant();
        var channels = ChannelWords.Where(c => c.Words.Any(w => ContainsTerm(lower, w))).Select(c => c.Channel).ToList();
        if (bus is null && (lower.Contains("multiple business units") || lower.Contains("several business units") || lower.Contains("multiple divisions")))
            bus = null; // explicitly unknown count - clarification will ask

        var agile = ContainsAny(lower, "agile", "scrum", "safe", "kanban", "sprint", "devops");
        var traditional = ContainsAny(lower, "waterfall", "traditional", "pmo", "stage-gate", "stage gate", "prince2", "pmbok");
        string? methodology = (agile, traditional) switch
        {
            (true, true) => "hybrid",
            (true, false) => "agile",
            (false, true) => "traditional",
            _ => null,
        };
        if (lower.Contains("hybrid")) methodology = "hybrid";

        string? deployment = null;
        if (ContainsAny(lower, "on-prem", "on prem", "on-premises", "self-hosted", "self hosted")) deployment = "on-premises";
        else if (ContainsAny(lower, "saas", "cloud-based", "cloud based", "in the cloud", "hosted")) deployment = "saas";

        var systems = KnownSystems.Where(s => ContainsTerm(lower, s.ToLowerInvariant())).Distinct().ToList();

        return new OrganizationProfile
        {
            Employees = employees,
            ProjectManagers = pms,
            PortfolioManagers = portfolio,
            ResourceManagers = rms,
            BusinessUnits = bus,
            Executives = execs,
            TeamMembers = team,
            ServiceAgents = agents,
            Supervisors = supervisors,
            AnnualInteractions = interactions,
            Channels = channels,
            Methodology = methodology,
            DeploymentPreference = deployment,
            ExistingSystems = systems,
        };
    }

    private static void AddInferred(List<Requirement> list, VendorPack pack, string capabilityCode, string why)
    {
        if (list.Exists(r => r.CapabilityCode == capabilityCode)) return;
        if (!pack.Capabilities.Any(c => c.Code == capabilityCode)) return;
        list.Add(new Requirement($"R{list.Count + 1}", why, capabilityCode, RequirementPriority.Should, RequirementOrigin.Inferred));
    }

    private static IEnumerable<string> Terms(Capability cap) =>
        new[] { cap.Name.ToLowerInvariant() }.Concat(cap.Synonyms.Select(s => s.ToLowerInvariant()));

    // A need the customer describes as a current pain is a must-address requirement.
    [GeneratedRegex(@"\b(struggl\w*|no (?:visibility|insight|single|central|clear|real)|over-?allocat\w*|overrun\w*|can'?t|cannot|unable|too many|slow|delay\w*|missed|lack\w*|poor)\b", RegexOptions.IgnoreCase)]
    private static partial Regex PainMarkers();

    private static RequirementPriority DetectPriority(string lower)
    {
        if (CouldMarkers.Any(lower.Contains)) return RequirementPriority.Could;
        if (MustMarkers.Any(m => ContainsTerm(lower, m)) || PainMarkers().IsMatch(lower)) return RequirementPriority.Must;
        return RequirementPriority.Should;
    }

    private static bool LooksLikeRequirement(string lower) =>
        lower.Length > 15 && (MustMarkers.Any(m => ContainsTerm(lower, m)) || ContainsAny(lower, "want", "looking for", "support", "ability to"));

    private static bool ContainsAny(string text, params string[] terms) => terms.Any(t => ContainsTerm(text, t));

    public static bool ContainsTerm(string text, string term)
    {
        var idx = 0;
        while ((idx = text.IndexOf(term, idx, StringComparison.Ordinal)) >= 0)
        {
            var before = idx == 0 || !char.IsLetterOrDigit(text[idx - 1]);
            var end = idx + term.Length;
            var after = end >= text.Length || !char.IsLetterOrDigit(text[end]) || (end + 1 <= text.Length && text[end] == 's' && (end + 1 == text.Length || !char.IsLetterOrDigit(text[end + 1])));
            if (before && after) return true;
            idx = end;
        }
        return false;
    }

    private static string Trim(string s) => s.Length <= 160 ? s : s[..157] + "...";
}
