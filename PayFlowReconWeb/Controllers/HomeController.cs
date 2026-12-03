using System.Diagnostics;
using Microsoft.AspNetCore.Mvc;
using PayFlowReconWeb.Models;

namespace PayFlowReconWeb.Controllers;

/// <summary>Only the error page is left from the template; the app starts at the dashboard.</summary>
public class HomeController : Controller
{
    [ResponseCache(Duration = 0, Location = ResponseCacheLocation.None, NoStore = true)]
    public IActionResult Error()
    {
        return View(new ErrorViewModel { RequestId = Activity.Current?.Id ?? HttpContext.TraceIdentifier });
    }
}
