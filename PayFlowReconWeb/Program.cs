using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Data;
using PayFlowReconWeb.Services;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddControllersWithViews();

var connectionString = builder.Configuration.GetConnectionString("DefaultConnection")
    ?? throw new InvalidOperationException("Connection string 'DefaultConnection' not found.");
builder.Services.AddDbContext<PayFlowContext>(options => options.UseSqlServer(connectionString,
    // The engine procedures take ~10 s on 50k rows; the default 30 s timeout leaves too little headroom.
    sql => sql.CommandTimeout(120)));

// Scoped = one instance per HTTP request, sharing that request's DbContext (and its transaction).
builder.Services.AddScoped<ExceptionWorkflow>();
builder.Services.AddScoped<FraudReview>();

var app = builder.Build();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Home/Error");
}
// The UI is in English, so dates and numbers are too ("13 Nov", not "13 Kas"), whatever the server's
// Windows language. Without this, ToString("dd MMM") follows the machine's culture.
app.UseRequestLocalization("en-US");

app.UseStaticFiles();
app.UseRouting();
app.UseAuthorization();

app.MapControllerRoute(
    name: "default",
    pattern: "{controller=Dashboard}/{action=Index}/{id?}");

app.Run();
